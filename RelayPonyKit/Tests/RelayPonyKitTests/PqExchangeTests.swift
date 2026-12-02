//
//  PqExchangeTests.swift
//  RelayPonyKitTests
//
//  C5: the post-quantum key exchange, headless. Two (or three) complete clients exchange `RPG1`
//  messages through in-memory queues; each opens what it is sent with its own identities, as the
//  app's inbox and LAN paths do. Mirrors the Android PqExchangeTests.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

@MainActor
final class PqExchangeTests: XCTestCase {

    private final class Net {
        var queues: [String: [Data]] = [:]
        var sent = 0
        /// Everything ever sent, for replay tests.
        var log: [(to: String, payload: Data)] = []
        func send(_ to: String, _ payload: Data) {
            sent += 1
            log.append((to, payload))
            queues[to, default: []].append(payload)
        }
    }

    @MainActor
    private final class Client {
        let x = X25519Identity.generate()
        var pq: PqIdentity
        var handle: String { x.ageRecipient }
        var scalar: Data { x.privateKey }
        let trust = InMemoryTrustStore()
        let store = InMemoryPqPeerStore()
        var events: [PqExchange.Event] = []
        var clock: Int64 = 1_000
        let net: Net
        var exchange: PqExchange!

        init(_ net: Net) throws {
            self.net = net
            pq = try PqIdentity.generate()
            build()
        }

        private func build() {
            exchange = PqExchange(myScalar: scalar, myHandle: handle, pqIdentity: pq, trust: trust, store: store,
                                  send: { [net] to, payload in net.send(to, payload) },
                                  now: { [unowned self] in self.clock })
            exchange.onEvent = { [unowned self] in self.events.append($0) }
        }

        /// A restore that kept the X25519 identity and pins but made a new hybrid key and lost the records.
        func restoreWithNewPqKey() throws {
            pq = try PqIdentity.generate()
            for h in store.all().keys { store.remove(h) }
            build()
        }

        func open(_ sealed: Data) -> String? { try? PairMessages.open(sealed, identities: [x, pq.hybrid]) }

        /// Deliver everything queued for this device. Returns how many messages arrived.
        func pump() -> Int {
            var n = 0
            while var q = net.queues[handle], !q.isEmpty {
                let sealed = q.removeFirst()
                net.queues[handle] = q
                n += 1
                clock += 10
                if let plain = open(sealed) { exchange.onMessage(plain) }
            }
            return n
        }
    }

    private func pair(_ a: Client, _ b: Client) throws {
        try a.trust.pin(handle: b.handle, name: "B", nowMs: 1)
        try b.trust.pin(handle: a.handle, name: "A", nowMs: 1)
    }

    /// Pump everyone until nothing moves.
    private func settle(_ clients: Client..., file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<50 {
            if clients.reduce(0, { $0 + $1.pump() }) == 0 { return }
        }
        XCTFail("the exchange did not settle", file: file, line: line)
    }

    private func assertPostQuantum(_ a: Client, _ b: Client, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(a.exchange.isReady(b.handle), "A is not ready", file: file, line: line)
        XCTAssertTrue(b.exchange.isReady(a.handle), "B is not ready", file: file, line: line)
        let sa = try XCTUnwrap(a.exchange.pairSecret(b.handle), file: file, line: line)
        XCTAssertEqual(sa, b.exchange.pairSecret(a.handle), file: file, line: line)
        XCTAssertEqual(
            try PqPair.k5(myScalar: a.scalar, myHandle: a.handle, peerHandle: b.handle, pairSecret: sa, info: PqPair.helloInfo),
            try PqPair.k5(myScalar: b.scalar, myHandle: b.handle, peerHandle: a.handle, pairSecret: sa, info: PqPair.helloInfo),
            file: file, line: line)
    }

    func testOneSideStarts_bothEndPostQuantum_inFourMessages() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        settle(a, b)
        try assertPostQuantum(a, b)
        XCTAssertEqual(net.sent, 4)
        XCTAssertEqual(a.events, [.ready(b.handle)])
        XCTAssertEqual(b.events, [.ready(a.handle)])
    }

    func testBothStartAtOnce_stillConverges() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        b.exchange.start(a.handle)
        settle(a, b)
        try assertPostQuantum(a, b)
        XCTAssertEqual(a.events.count, 1)
        XCTAssertEqual(b.events.count, 1)
    }

    func testOnceReady_startSendsNothing_andStartIsThrottled() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        a.exchange.start(b.handle)
        XCTAssertEqual(net.sent, 1)                       // throttled
        a.exchange.start(b.handle, force: true)
        XCTAssertEqual(net.sent, 2)
        a.clock += PqExchange.startIntervalMs
        a.exchange.start(b.handle)
        XCTAssertEqual(net.sent, 3)
        settle(a, b)
        try assertPostQuantum(a, b)
        let before = net.sent
        a.clock += 10 * 60_000
        a.exchange.start(b.handle, force: true)
        b.exchange.start(a.handle, force: true)
        XCTAssertEqual(net.sent, before)
    }

    func testPeerThatNeverAnswers_staysClassical() throws {
        // What a 4.x device does: it opens the message, does not know RPG1, and drops it.
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        net.queues[b.handle] = []
        XCTAssertFalse(a.exchange.isReady(b.handle))
        XCTAssertNil(a.exchange.pairSecret(b.handle))
        XCTAssertTrue(a.events.isEmpty)
    }

    func testLostMessageIsRecoveredByTheNextStart() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        _ = b.pump()                                      // B answers the offer
        _ = a.pump()                                      // A answers with its key and confirm
        net.queues[b.handle] = []                         // ...which is lost
        XCTAssertFalse(a.exchange.isReady(b.handle))
        XCTAssertFalse(b.exchange.isReady(a.handle))
        a.clock += PqExchange.startIntervalMs
        a.exchange.start(b.handle)
        settle(a, b)
        try assertPostQuantum(a, b)
    }

    func testFirstMessageGoesToTheHandle_laterOnesOnlyOpenWithTheHybridKey() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        let offer = String(decoding: net.log[0].payload.prefix(200), as: UTF8.self)
        XCTAssertTrue(offer.contains("-> X25519 "))
        _ = b.pump()
        XCTAssertEqual(net.log[1].to, a.handle)
        let answer = net.log[1].payload
        let header = String(decoding: answer.prefix(200), as: UTF8.self)
        XCTAssertTrue(header.contains("-> mlkem768x25519 "))
        XCTAssertFalse(header.contains("-> X25519 "))
        XCTAssertLessThanOrEqual(answer.count, PairMessages.maxSealedBytes)
        // The X25519 identity alone cannot open it.
        XCTAssertNil(try? PairMessages.open(answer, identity: a.x))
    }

    func testMessagesFromAnUnpairedDeviceAreDropped() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try a.trust.pin(handle: b.handle, name: "B", nowMs: 1)     // A pinned B, but B never pinned A
        a.exchange.start(b.handle)
        _ = b.pump()
        XCTAssertEqual(net.sent, 1)
        XCTAssertNil(b.store.get(a.handle))
    }

    func testMessageForAnotherDevice_andTamperedOnes_areDropped() throws {
        let net = Net(); let a = try Client(net), b = try Client(net), c = try Client(net)
        try pair(a, b); try pair(a, c); try pair(b, c)
        a.exchange.start(b.handle)
        let toB = try XCTUnwrap(b.open(net.log[0].payload))
        c.exchange.onMessage(toB)                         // C is handed a message addressed to B
        XCTAssertNil(c.store.get(a.handle))

        var parts = toB.components(separatedBy: "|")
        parts[5] = String(try XCTUnwrap(Int64(parts[5])) + 1)     // change atMs, keep the old tag
        b.exchange.onMessage(parts.joined(separator: "|"))
        XCTAssertNil(b.store.get(a.handle))
        b.exchange.onMessage("RPG1|garbage")
        b.exchange.onMessage("")
        XCTAssertEqual(net.sent, 1)
    }

    func testReplaysAreDropped() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        settle(a, b)
        try assertPostQuantum(a, b)
        let secret = a.exchange.pairSecret(b.handle)
        let before = net.sent
        for entry in net.log {
            let client = entry.to == a.handle ? a : b
            if let plain = client.open(entry.payload) { client.exchange.onMessage(plain) }
        }
        XCTAssertEqual(net.sent, before)
        try assertPostQuantum(a, b)
        XCTAssertEqual(a.exchange.pairSecret(b.handle), secret)
    }

    func testRestoredPeerWithNewHybridKey_reKeysWithoutPairingAgain() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        settle(a, b)
        let old = a.exchange.pairSecret(b.handle)

        b.clock += 60_000
        try b.restoreWithNewPqKey()
        b.exchange.start(a.handle)
        settle(a, b)

        try assertPostQuantum(a, b)
        XCTAssertNotEqual(a.exchange.pairSecret(b.handle), old)
        XCTAssertTrue(a.events.contains(.keyChanged(b.handle)))
        XCTAssertEqual(a.events.last, .ready(b.handle))
    }

    func testPeerThatLostItsRecordButKeptItsKey_reKeys() throws {
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        a.exchange.start(b.handle)
        settle(a, b)
        b.clock += 60_000
        b.store.remove(a.handle)
        b.exchange.start(a.handle, force: true)
        settle(a, b)
        try assertPostQuantum(a, b)
        XCTAssertFalse(a.events.contains(.keyChanged(b.handle)))
    }

    func testForgetDropsTheRecord_andThreeDevicesEachHaveTheirOwnSecret() throws {
        let net = Net(); let a = try Client(net), b = try Client(net), c = try Client(net)
        try pair(a, b); try pair(a, c); try pair(b, c)
        a.exchange.start(b.handle); a.exchange.start(c.handle); b.exchange.start(c.handle)
        settle(a, b, c)
        try assertPostQuantum(a, b); try assertPostQuantum(a, c); try assertPostQuantum(b, c)
        XCTAssertNotEqual(a.exchange.pairSecret(b.handle), a.exchange.pairSecret(c.handle))
        a.exchange.forget(b.handle)
        XCTAssertNil(a.store.get(b.handle))
        XCTAssertFalse(a.exchange.isReady(b.handle))
    }

    func testPairingServiceStartsTheExchangeAndRoutesItsMessages() throws {
        // The service is what the app feeds every opened inbox message and LAN PAIR frame to.
        let net = Net(); let a = try Client(net), b = try Client(net)
        try pair(a, b)
        func service(_ c: Client) -> PairingService {
            let s = PairingService(identity: c.x, myName: { "n" }, myInbox: { InboxIds.generate() }, myRelay: { "" },
                                   trust: c.trust, routes: InMemoryPeerRouteStore(), mailer: { _, _, _, _ in })
            s.pq = c.exchange
            s.pqIdentity = c.pq
            return s
        }
        let sa = service(a), sb = service(b)
        a.exchange.start(b.handle)
        for _ in 0..<10 {
            for (c, s) in [(a, sa), (b, sb)] {
                let q = net.queues[c.handle] ?? []
                net.queues[c.handle] = []
                // Alternate the two entry points: the LAN PAIR path (sealed) and the inbox path (opened).
                for (i, sealed) in q.enumerated() {
                    c.clock += 10
                    if i % 2 == 0 { s.onLanPair(sealed) } else if let plain = s.open(sealed) { s.onSealedPlain(plain) }
                }
            }
        }
        try assertPostQuantum(a, b)
        sa.forget(b.handle)
        XCTAssertNil(a.store.get(b.handle))
    }
}

//
//  WordCodePairingTests.swift
//  RelayPonyKitTests
//
//  Runs the real RelayPonyPake (the xcframework's macOS slice) on both sides of a word-code
//  pairing through an in-memory relay, concurrently, the way two phones would.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

private actor FakeMailboxRelay: PakeMailboxes {
    private var boxes: [String: [Data]] = [:]
    private var next = 47

    func mboxSend(_ mailbox: String, payload: Data) async throws { boxes[mailbox, default: []].append(payload) }
    func mboxPoll(_ mailbox: String) async -> [Data] { let q = boxes[mailbox] ?? []; boxes[mailbox] = []; return q }
    func claimNameplate() async throws -> RelayClient.Nameplate {
        defer { next += 1 }
        return RelayClient.Nameplate(number: next, token: String(repeating: "0", count: 64), ttlSeconds: 600)
    }
    func releaseNameplate(_ n: RelayClient.Nameplate) async {}
}

final class WordCodePairingTests: XCTestCase {

    private func details(_ name: String) -> PakeDetails {
        PakeDetails(handle: X25519Identity.generate().ageRecipient, name: name, inboxId: InboxIds.generate(), relay: "")
    }

    func testDetails_matchTheRustVector() throws {
        let ref = "RPX1|age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72|Test+Phone+8|QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8|"
        let d = PakeDetails(handle: "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72", name: "Test Phone 8",
                            inboxId: "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8", relay: "")
        XCTAssertEqual(d.encode(), ref)
        XCTAssertEqual(try PakeDetails.decode(ref), d)
    }

    func testMatchingCodesPair_wrongCodeIsAMismatchOnBothSides() async throws {
        let relay = FakeMailboxRelay()
        let a = details("Phone A"), b = details("Tablet B")
        let pa = WordCodePairing(me: a, mailboxesFor: { _ in relay }, pollIntervalMs: 20)
        let pb = WordCodePairing(me: b, mailboxesFor: { _ in relay }, pollIntervalMs: 20)

        let shown = try await pa.claim()
        XCTAssertTrue(shown.code.hasPrefix("47-"))
        async let ra = pa.runAsA(shown, timeoutMs: 5_000)
        async let rb = pb.runAsB(code: shown.code.uppercased().replacingOccurrences(of: "-", with: " "), timeoutMs: 5_000)
        let (resA, resB) = await (ra, rb)
        XCTAssertEqual(resA, .paired(b))
        XCTAssertEqual(resB, .paired(a))

        let shown2 = try await pa.claim()
        async let ra2 = pa.runAsA(shown2, timeoutMs: 5_000)
        async let rb2 = pb.runAsB(code: "\(shown2.nameplate.number)-wrong-words-here", timeoutMs: 5_000)
        let (resA2, resB2) = await (ra2, rb2)
        XCTAssertEqual(resA2, .mismatch)
        XCTAssertEqual(resB2, .mismatch)
    }

    func testNobodyAnswers_timesOut() async throws {
        let relay = FakeMailboxRelay()
        let pa = WordCodePairing(me: details("A"), mailboxesFor: { _ in relay }, pollIntervalMs: 20)
        let shown = try await pa.claim()
        let r = await pa.runAsA(shown, timeoutMs: 200)
        XCTAssertEqual(r, .timeout)
    }
}

//
//  WordCodePairing.swift
//  RelayPonyKit
//
//  Word-code pairing over a relay (PROTOCOL_v3.md section 7), the iOS twin of the Android
//  WordCodePairing. The crypto is RelayPonyPake's (Rust, via UniFFI); this only moves its messages
//  through the relay mailboxes and turns the result into the other device's PakeDetails. The
//  caller pins the peer and stores its route on `.paired`.
//

import Foundation
import RelayPonyPake

/// What each side sends the other under the PAKE key: `RPX1|handle|form(name)|inboxId|form(relay)`.
public struct PakeDetails: Equatable, Sendable {
    public let handle: String
    public let name: String
    public let inboxId: String
    public let relay: String

    public init(handle: String, name: String, inboxId: String, relay: String) {
        self.handle = handle; self.name = name; self.inboxId = inboxId; self.relay = relay
    }

    public func encode() -> String {
        ["RPX1", handle, QrPayload.formURLEncode(name), inboxId, QrPayload.formURLEncode(relay)].joined(separator: "|")
    }

    public static func decode(_ text: String) throws -> PakeDetails {
        let p = text.components(separatedBy: "|")
        guard p.count == 5, p[0] == "RPX1", p[1].hasPrefix("age1"), InboxIds.isValid(p[3]) else {
            throw PairingError.malformed("pairing details")
        }
        return PakeDetails(handle: p[1], name: QrPayload.formURLDecode(p[2]), inboxId: p[3], relay: QrPayload.formURLDecode(p[4]))
    }
}

/// The relay operations word-code pairing needs. RelayClient conforms; tests use an in-memory fake.
public protocol PakeMailboxes: Sendable {
    func mboxSend(_ mailbox: String, payload: Data) async throws
    func mboxPoll(_ mailbox: String) async -> [Data]
    func claimNameplate() async throws -> RelayClient.Nameplate
    func releaseNameplate(_ n: RelayClient.Nameplate) async
}

extension RelayClient: PakeMailboxes {}

public struct WordCodePairing: Sendable {

    public struct Shown: Sendable {
        public let code: String
        public let nameplate: RelayClient.Nameplate
        public let relay: String
    }

    public enum Result: Equatable, Sendable {
        case paired(PakeDetails)
        /// The codes differed. The attempt is spent; start over with a new code.
        case mismatch
        /// Nobody answered in time ("Code not found or expired").
        case timeout
        case cancelled
        case failed(String)
    }

    private let me: PakeDetails
    private let mailboxesFor: @Sendable (String) -> PakeMailboxes
    private let pollInterval: UInt64

    public init(me: PakeDetails, mailboxesFor: @escaping @Sendable (String) -> PakeMailboxes, pollIntervalMs: UInt64 = 700) {
        self.me = me
        self.mailboxesFor = mailboxesFor
        self.pollInterval = pollIntervalMs * 1_000_000
    }

    /// Side A: claim a nameplate on this device's relay and make a code for it.
    public func claim() async throws -> Shown {
        let n = try await mailboxesFor(me.relay).claimNameplate()
        return Shown(code: try pakeGenerateCode(nameplate: UInt32(n.number)), nameplate: n, relay: me.relay)
    }

    /// Side A: wait for the other device and pair. Always releases the nameplate.
    /// How long the side showing a code waits for the other device: the code's 10 minute
    /// lifetime, ending a little before the relay's 600 s nameplate expiry.
    public static let shownCodeWaitMs: Int64 = 590_000

    public func runAsA(_ shown: Shown, timeoutMs: Int64 = WordCodePairing.shownCodeWaitMs) async -> Result {
        let r = await run(code: shown.code, side: .a, nameplate: UInt32(shown.nameplate.number), relay: shown.relay, timeoutMs: timeoutMs)
        await mailboxesFor(shown.relay).releaseNameplate(shown.nameplate)
        return r
    }

    /// Side B: pair using a code read from the other device. `relay` is "" for the default relay.
    public func runAsB(code: String, relay: String = "", timeoutMs: Int64 = 120_000) async -> Result {
        guard let n = pakeNameplateOf(code: code) else { return .failed("That isn't a pairing code.") }
        return await run(code: code, side: .b, nameplate: n, relay: relay, timeoutMs: timeoutMs)
    }

    private func line(_ kind: String, _ bytes: Data) -> Data { Data("RPK1|\(kind)|\(B64u.encode(bytes))".utf8) }

    private func run(code: String, side: PakeSide, nameplate: UInt32, relay: String, timeoutMs: Int64) async -> Result {
        let box = mailboxesFor(relay)
        let mine = pakeMailboxId(nameplate: nameplate, relay: relay, side: side)
        let theirs = pakeMailboxId(nameplate: nameplate, relay: relay, side: side == .a ? .b : .a)
        guard let s = try? PakeSession(code: code, side: side) else { return .failed("That isn't a pairing code.") }
        do { try await box.mboxSend(theirs, payload: line("pake", s.outbound())) } catch { return .failed(error.localizedDescription) }

        var finished = false
        var pendingData: Data?
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if Task.isCancelled { return .cancelled }
            for raw in await box.mboxPoll(mine) {
                guard let text = String(data: raw, encoding: .utf8) else { continue }
                if text.hasPrefix("RPK1|pake|"), !finished {
                    guard let peerMsg = B64u.decode(String(text.dropFirst("RPK1|pake|".count))) else { continue }
                    do { try s.finish(peer: peerMsg) } catch { return .failed("The other device sent something unexpected.") }
                    finished = true
                    do {
                        let sealed = try s.sealData(plain: Data(me.encode().utf8))
                        try await box.mboxSend(theirs, payload: line("data", sealed))
                    } catch { return .failed(error.localizedDescription) }
                } else if text.hasPrefix("RPK1|data|") {
                    pendingData = B64u.decode(String(text.dropFirst("RPK1|data|".count)))
                }
            }
            if finished, let data = pendingData {
                guard let plain = try? s.openData(sealed: data) else { return .mismatch }
                guard let text = String(data: plain, encoding: .utf8), let peer = try? PakeDetails.decode(text) else {
                    return .failed("The other device sent something unexpected.")
                }
                if peer.handle == me.handle { return .failed("That's this device's own code.") }
                return .paired(peer)
            }
            try? await Task.sleep(nanoseconds: pollInterval)
        }
        return .timeout
    }
}

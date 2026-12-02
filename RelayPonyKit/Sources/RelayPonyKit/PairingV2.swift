//
//  PairingV2.swift
//  RelayPonyKit
//
//  Protocol v3 pairing (PROTOCOL_v3.md sections 3 to 5): base64url, the v2 pairing QR, SAS v2,
//  the PAIR_REQ / PAIR_ACK / inbox-announcement messages, and the state each side keeps during
//  mutual pairing. The iOS twin of the Android pairing package; both are checked against the same
//  vectors (vectors/p1_vectors.json).
//

import Foundation
import CryptoKit
import Security
import AgePonyCore

// MARK: - base64url

public enum B64u {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        guard text.range(of: "^[A-Za-z0-9_-]*$", options: .regularExpression) != nil, text.count % 4 != 1 else { return nil }
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        guard let d = Data(base64Encoded: s), encode(d) == text else { return nil }   // canonical only
        return d
    }
}

// MARK: - Inbox ids

/// Private relay inbox ids: 32 random bytes, base64url without padding (43 characters).
public enum InboxIds {
    public static func generate() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return B64u.encode(Data(b))
    }

    public static func isValid(_ id: String) -> Bool {
        id.count == 43 && (B64u.decode(id)?.count ?? 0) == 32
    }
}

func randomNonce16() -> Data {
    var b = [UInt8](repeating: 0, count: 16)
    _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
    return Data(b)
}

// MARK: - QR v2

public enum PairingError: Error, Equatable {
    case malformed(String)
    case badTag
    case notForThisPairing
}

/// `RP2|<scheme>|<handle>|<form(name)>|<b64u(pairNonce)>|<inboxId>|<form(relay)>`
public struct QrPayloadV2: Equatable {
    public static let magic = "RP2"

    public let schemeId: UInt8
    public let recipientHandle: String
    public let deviceName: String
    public let pairNonce: Data
    public let inboxId: String
    /// Normalized relay base URL, empty for the default relay.
    public let relay: String

    public init(schemeId: UInt8 = 0x01, recipientHandle: String, deviceName: String, pairNonce: Data, inboxId: String, relay: String = "") {
        self.schemeId = schemeId
        self.recipientHandle = recipientHandle
        self.deviceName = deviceName
        self.pairNonce = pairNonce
        self.inboxId = inboxId
        self.relay = relay
    }

    public func encode() throws -> String {
        guard recipientHandle.hasPrefix("age1") else { throw PairingError.malformed("handle") }
        guard pairNonce.count == 16 else { throw PairingError.malformed("nonce") }
        guard InboxIds.isValid(inboxId) else { throw PairingError.malformed("inbox") }
        return [Self.magic, String(format: "%02x", Int(schemeId)), recipientHandle,
                QrPayload.formURLEncode(deviceName), B64u.encode(pairNonce), inboxId,
                QrPayload.formURLEncode(relay)].joined(separator: "|")
    }

    public static func decode(_ text: String) throws -> QrPayloadV2 {
        let p = text.components(separatedBy: "|")
        guard p.count == 7, p[0] == magic else { throw PairingError.malformed("expected 7 fields") }
        guard let scheme = UInt8(p[1], radix: 16) else { throw PairingError.malformed("scheme") }
        guard p[2].hasPrefix("age1"), (20...200).contains(p[2].count) else { throw PairingError.malformed("handle") }
        guard let nonce = B64u.decode(p[4]), nonce.count == 16 else { throw PairingError.malformed("nonce") }
        guard InboxIds.isValid(p[5]) else { throw PairingError.malformed("inbox") }
        return QrPayloadV2(schemeId: scheme, recipientHandle: p[2], deviceName: QrPayload.formURLDecode(p[3]),
                           pairNonce: nonce, inboxId: p[5], relay: QrPayload.formURLDecode(p[6]))
    }
}

/// A scanned code was an `RP1` code, the one-way pairing code RelayPony 3 showed. 5.0 no longer
/// pairs with it (PROTOCOL_v4.md section 7.1); the other device needs updating.
public struct OldPairingCodeError: Error, Equatable {
    public init() {}
}

public enum ScannedQr {
    /// Decodes an `RP2` code. Throws `OldPairingCodeError` for `RP1`, and the decoder's own error
    /// for anything else.
    public static func decode(_ text: String) throws -> QrPayloadV2 {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("RP1|"), t.split(separator: "|", omittingEmptySubsequences: false).count == 4 {
            throw OldPairingCodeError()
        }
        return try QrPayloadV2.decode(t)
    }
}

// MARK: - SAS v2

public enum SasV2 {
    public static func digest(handleA: String, handleB: String, nonceA: Data, nonceB: Data) -> Data {
        let lo = min(handleA, handleB), hi = max(handleA, handleB)
        var h = SHA256()
        h.update(data: Data("relaypony-sas-v2".utf8)); h.update(data: Data([0]))
        h.update(data: Data(lo.utf8)); h.update(data: Data([0]))
        h.update(data: Data(hi.utf8)); h.update(data: Data([0]))
        h.update(data: nonceA); h.update(data: nonceB)
        return Data(h.finalize())
    }

    /// The 8-digit code. `nonceA` is always the QR shower's, `nonceB` the scanner's.
    public static func code(handleA: String, handleB: String, nonceA: Data, nonceB: Data) -> String {
        let d = [UInt8](digest(handleA: handleA, handleB: handleB, nonceA: nonceA, nonceB: nonceB))
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[i]) }
        let s = String(v % 100_000_000)
        return String(repeating: "0", count: 8 - s.count) + s
    }

    /// "49127512" -> "4912 7512".
    public static func display(_ code: String) -> String {
        code.count == 8 ? String(code.prefix(4)) + " " + String(code.suffix(4)) : code
    }
}

// MARK: - Messages

public enum PairMessages {
    public static let ackInfo = Data("relaypony/pair/ack/v1".utf8)
    public static let inboxInfo = Data("relaypony/inbox/v1".utf8)
    public static let unpairInfo = Data("relaypony/unpair/v1".utf8)
    public static let maxSealedBytes = 16 * 1024

    static func key(myScalar: Data, myHandle: String, peerHandle: String, info: Data) throws -> SymmetricKey {
        let peerPublic = try X25519Recipient(ageRecipient: peerHandle).publicKey
        return try PeerKey.derive(myScalar: myScalar, peerPublic: peerPublic, myHandle: myHandle, peerHandle: peerHandle, info: info)
    }

    static func tag(_ key: SymmetricKey, _ body: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key))
    }

    static func splitTagged(_ plain: String) throws -> (String, Data) {
        guard let cut = plain.range(of: "|", options: .backwards) else { throw PairingError.malformed("no tag") }
        let tagHex = String(plain[cut.upperBound...])
        guard tagHex.count == 64, let tag = try? SignalBlob.unhex(tagHex) else { throw PairingError.badTag }
        return (String(plain[..<cut.lowerBound]), tag)
    }

    // PAIR_REQ (B -> A)
    public struct PairRequest: Equatable {
        public let handle: String
        public let name: String
        public let inboxId: String
        public let relay: String
        public let nonceA: Data
        public let nonceB: Data

        public init(handle: String, name: String, inboxId: String, relay: String, nonceA: Data, nonceB: Data) {
            self.handle = handle; self.name = name; self.inboxId = inboxId
            self.relay = relay; self.nonceA = nonceA; self.nonceB = nonceB
        }

        public func encode() -> String {
            ["RPQ1", handle, QrPayload.formURLEncode(name), inboxId, QrPayload.formURLEncode(relay),
             B64u.encode(nonceA), B64u.encode(nonceB)].joined(separator: "|")
        }

        public static func decode(_ plain: String) throws -> PairRequest {
            let p = plain.components(separatedBy: "|")
            guard p.count == 7, p[0] == "RPQ1", p[1].hasPrefix("age1"), InboxIds.isValid(p[3]),
                  let na = B64u.decode(p[5]), na.count == 16, let nb = B64u.decode(p[6]), nb.count == 16
            else { throw PairingError.malformed("pair request") }
            return PairRequest(handle: p[1], name: QrPayload.formURLDecode(p[2]), inboxId: p[3],
                               relay: QrPayload.formURLDecode(p[4]), nonceA: na, nonceB: nb)
        }
    }

    // PAIR_ACK (A -> B)
    public struct PairAck: Equatable {
        public let handleA: String
        public let handleB: String
        public let nonceB: Data
        public let ok: Bool
        public init(handleA: String, handleB: String, nonceB: Data, ok: Bool) {
            self.handleA = handleA; self.handleB = handleB; self.nonceB = nonceB; self.ok = ok
        }
        public var body: String { ["RPA1", handleA, handleB, B64u.encode(nonceB), ok ? "ok" : "no"].joined(separator: "|") }
    }

    public static func encodeAck(_ ack: PairAck, myScalar: Data) throws -> String {
        let k = try key(myScalar: myScalar, myHandle: ack.handleA, peerHandle: ack.handleB, info: ackInfo)
        return ack.body + "|" + SignalBlob.hex(tag(k, ack.body))
    }

    /// B's side: parse and verify. `expectedA` is the handle B scanned; the tag must prove it.
    public static func decodeAck(_ plain: String, myScalar: Data, myHandle: String, expectedA: String) throws -> PairAck {
        let (body, got) = try splitTagged(plain)
        let p = body.components(separatedBy: "|")
        guard p.count == 5, p[0] == "RPA1", p[3].count == 22, p[4] == "ok" || p[4] == "no" else { throw PairingError.malformed("ack") }
        guard p[1] == expectedA, p[2] == myHandle else { throw PairingError.notForThisPairing }
        let k = try key(myScalar: myScalar, myHandle: myHandle, peerHandle: expectedA, info: ackInfo)
        guard HMAC<SHA256>.isValidAuthenticationCode(got, authenticating: Data(body.utf8), using: k) else { throw PairingError.badTag }
        guard let nb = B64u.decode(p[3]) else { throw PairingError.malformed("nonce") }
        return PairAck(handleA: p[1], handleB: p[2], nonceB: nb, ok: p[4] == "ok")
    }

    // Inbox announcement
    public struct InboxAnnouncement: Equatable {
        public let from: String
        public let to: String
        public let inboxId: String
        public let relay: String
        public init(from: String, to: String, inboxId: String, relay: String) {
            self.from = from; self.to = to; self.inboxId = inboxId; self.relay = relay
        }
        public var body: String { ["RPI1", from, to, inboxId, QrPayload.formURLEncode(relay)].joined(separator: "|") }
    }

    public static func encodeInbox(_ a: InboxAnnouncement, myScalar: Data) throws -> String {
        let k = try key(myScalar: myScalar, myHandle: a.from, peerHandle: a.to, info: inboxInfo)
        return a.body + "|" + SignalBlob.hex(tag(k, a.body))
    }

    /// Parse and verify. The caller still checks that `from` is pinned.
    public static func decodeInbox(_ plain: String, myScalar: Data, myHandle: String) throws -> InboxAnnouncement {
        let (body, got) = try splitTagged(plain)
        let p = body.components(separatedBy: "|")
        guard p.count == 5, p[0] == "RPI1", p[1].hasPrefix("age1"), InboxIds.isValid(p[3]) else { throw PairingError.malformed("inbox") }
        guard p[2] == myHandle else { throw PairingError.notForThisPairing }
        let k = try key(myScalar: myScalar, myHandle: myHandle, peerHandle: p[1], info: inboxInfo)
        guard HMAC<SHA256>.isValidAuthenticationCode(got, authenticating: Data(body.utf8), using: k) else { throw PairingError.badTag }
        return InboxAnnouncement(from: p[1], to: p[2], inboxId: p[3], relay: QrPayload.formURLDecode(p[4]))
    }

    // Unpair notice (section 4.7)
    public struct Unpair: Equatable {
        public let from: String
        public let to: String
        public let atMs: Int64
        public init(from: String, to: String, atMs: Int64) {
            self.from = from; self.to = to; self.atMs = atMs
        }
        public var body: String { ["RPU1", from, to, String(atMs)].joined(separator: "|") }
    }

    public static func encodeUnpair(_ u: Unpair, myScalar: Data) throws -> String {
        let k = try key(myScalar: myScalar, myHandle: u.from, peerHandle: u.to, info: unpairInfo)
        return u.body + "|" + SignalBlob.hex(tag(k, u.body))
    }

    /// Parse and verify. The caller still checks that `from` is pinned and the notice is newer than the pin.
    public static func decodeUnpair(_ plain: String, myScalar: Data, myHandle: String) throws -> Unpair {
        let (body, got) = try splitTagged(plain)
        let p = body.components(separatedBy: "|")
        guard p.count == 4, p[0] == "RPU1", p[1].hasPrefix("age1"), let at = Int64(p[3]) else { throw PairingError.malformed("unpair") }
        guard p[2] == myHandle else { throw PairingError.notForThisPairing }
        let k = try key(myScalar: myScalar, myHandle: myHandle, peerHandle: p[1], info: unpairInfo)
        guard HMAC<SHA256>.isValidAuthenticationCode(got, authenticating: Data(body.utf8), using: k) else { throw PairingError.badTag }
        return Unpair(from: p[1], to: p[2], atMs: at)
    }

    // Sealing and dispatch
    public static func seal(toHandle: String, plain: String) throws -> Data {
        try Age.encrypt(plaintext: Data(plain.utf8), to: [X25519Recipient(ageRecipient: toHandle)])
    }

    public static func open(_ sealed: Data, identity: any AgeIdentity) throws -> String {
        try open(sealed, identities: [identity])
    }

    /// 5.0: open with every identity this device has (its X25519 key and its hybrid key), so a
    /// message sealed to either one opens.
    public static func open(_ sealed: Data, identities: [any AgeIdentity]) throws -> String {
        guard sealed.count <= maxSealedBytes else { throw PairingError.malformed("too large") }
        let d = try Age.decrypt(ciphertext: sealed, identities: identities)
        guard let s = String(data: d, encoding: .utf8) else { throw PairingError.malformed("not text") }
        return s
    }

    public enum Kind: Equatable { case signal, pairRequest, pairAck, inbox, unpair, pqKey, unknown }

    public static func kind(of plain: String) -> Kind {
        if plain.hasPrefix("RPS2|") { return .signal }
        if plain.hasPrefix("RPS3|") { return .signal }      // 5.0, PROTOCOL_v4.md section 6
        if plain.hasPrefix("RPQ1|") { return .pairRequest }
        if plain.hasPrefix("RPA1|") { return .pairAck }
        if plain.hasPrefix("RPI1|") { return .inbox }
        if plain.hasPrefix("RPU1|") { return .unpair }
        if plain.hasPrefix("RPG1|") { return .pqKey }       // 5.0, PROTOCOL_v4.md section 4
        return .unknown
    }
}

// MARK: - Flow state

public enum PairingFlow {
    public static let validityMs: Int64 = 5 * 60 * 1000

    /// The QR shower (A). Only the latest nonce is valid, for 5 minutes and one request.
    public final class Shower {
        private var nonce: Data?
        private var issuedAt: Int64 = 0
        private var used = false

        public struct Pending: Equatable {
            public let request: PairMessages.PairRequest
            public let code: String
        }

        public init() {}

        public func newQr(handle: String, name: String, inboxId: String, relay: String, nowMs: Int64) -> QrPayloadV2 {
            let n = randomNonce16()
            nonce = n; issuedAt = nowMs; used = false
            return QrPayloadV2(recipientHandle: handle, deviceName: name, pairNonce: n, inboxId: inboxId, relay: relay)
        }

        public func remainingMs(nowMs: Int64) -> Int64 {
            guard nonce != nil, !used else { return 0 }
            return max(0, issuedAt + PairingFlow.validityMs - nowMs)
        }

        public func accept(_ req: PairMessages.PairRequest, myHandle: String, nowMs: Int64) -> Pending? {
            guard let n = nonce, !used, nowMs >= issuedAt, nowMs - issuedAt <= PairingFlow.validityMs,
                  req.nonceA == n, req.handle != myHandle else { return nil }
            used = true
            return Pending(request: req, code: SasV2.code(handleA: myHandle, handleB: req.handle, nonceA: n, nonceB: req.nonceB))
        }
    }

    /// The scanner (B).
    public final class Scanner {
        public struct Outstanding: Equatable {
            public let qr: QrPayloadV2
            public let nonceB: Data
            public let sentAt: Int64
            public let code: String
        }

        private var outstanding: [Data: Outstanding] = [:]

        public init() {}

        public func request(qr: QrPayloadV2, myHandle: String, myName: String, myInbox: String, myRelay: String,
                            nowMs: Int64) throws -> (PairMessages.PairRequest, Outstanding) {
            guard qr.recipientHandle != myHandle else { throw PairingError.notForThisPairing }
            let nb = randomNonce16()
            let req = PairMessages.PairRequest(handle: myHandle, name: myName, inboxId: myInbox, relay: myRelay,
                                               nonceA: qr.pairNonce, nonceB: nb)
            let o = Outstanding(qr: qr, nonceB: nb, sentAt: nowMs,
                                code: SasV2.code(handleA: qr.recipientHandle, handleB: myHandle, nonceA: qr.pairNonce, nonceB: nb))
            outstanding[nb] = o
            return (req, o)
        }

        public func complete(_ ack: PairMessages.PairAck, nowMs: Int64) -> Outstanding? {
            guard let o = outstanding.removeValue(forKey: ack.nonceB) else { return nil }
            guard o.qr.recipientHandle == ack.handleA, nowMs - o.sentAt <= PairingFlow.validityMs else { return nil }
            return o
        }

        public func cancel(nonceB: Data) { outstanding.removeValue(forKey: nonceB) }
    }
}

/// Where to reach a paired device on the relay.
public struct PeerRoute: Codable, Equatable {
    public let inboxId: String
    public let relay: String
    public init(inboxId: String, relay: String) { self.inboxId = inboxId; self.relay = relay }
}

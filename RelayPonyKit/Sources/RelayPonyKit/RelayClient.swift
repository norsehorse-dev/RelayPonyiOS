//
//  RelayClient.swift
//  RelayPonyKit
//
//  Relay 2.0 client ops (PROTOCOL_v3.md section 8): feature detection, private mailboxes and
//  word-code nameplates. Signaling send/poll by handle stays in RelaySignaling. Payloads cross the
//  relay as standard base64 of the message bytes; callers pass and get raw bytes.
//

import Foundation

public final class RelayClient: @unchecked Sendable {

    public struct Info: Equatable, Sendable {
        public let version: String
        public let features: Set<String>
        public var hasMailboxes: Bool { features.contains("mbox") }
        public var hasNameplates: Bool { features.contains("nameplate") }
    }

    public struct Nameplate: Equatable, Sendable {
        public let number: Int
        public let token: String
        public let ttlSeconds: Int
    }

    public enum RelayError: Error, Equatable { case unreachable, refused(String) }

    private let endpoint: URL
    private let session: URLSession

    public init(relayBase: URL = RelayConfig.baseURL, session: URLSession = .shared) {
        self.endpoint = relayBase.appendingPathComponent("api/signal")
        self.session = session
    }

    /// Relay version and features, or nil for a 1.x relay or no answer.
    public func info() async -> Info? {
        guard let o = await post(["op": "info"]), o["ok"] as? Bool == true else { return nil }
        return Info(version: o["version"] as? String ?? "", features: Set(o["features"] as? [String] ?? []))
    }

    /// Whether this relay has mailboxes: true or false once it has answered, nil when it couldn't
    /// be reached. A 1.x relay answers the `info` op with an error, which reads as false.
    public func hasMailboxes() async -> Bool? {
        guard let o = await post(["op": "info"]) else { return nil }
        guard o["ok"] as? Bool == true else { return false }
        return (o["features"] as? [String] ?? []).contains("mbox")
    }

    public func mboxSend(_ mailbox: String, payload: Data) async throws {
        guard let o = await post(["op": "mbox.send", "to": mailbox, "payload": payload.base64EncodedString()]) else {
            throw RelayError.unreachable
        }
        guard o["ok"] as? Bool == true else { throw RelayError.refused(o["error"] as? String ?? "unknown") }
    }

    /// Everything queued for `mailbox`; the relay deletes what it returns. Empty on any failure.
    public func mboxPoll(_ mailbox: String) async -> [Data] {
        guard let o = await post(["op": "mbox.poll", "for": mailbox]), let blobs = o["blobs"] as? [String] else { return [] }
        return blobs.compactMap { Data(base64Encoded: $0) }
    }

    public func claimNameplate() async throws -> Nameplate {
        guard let o = await post(["op": "nameplate.claim"]) else { throw RelayError.unreachable }
        guard o["ok"] as? Bool == true, let n = o["nameplate"] as? Int, let t = o["token"] as? String else {
            throw RelayError.refused(o["error"] as? String ?? "unknown")
        }
        return Nameplate(number: n, token: t, ttlSeconds: o["ttl"] as? Int ?? 600)
    }

    /// Best effort; a nameplate that isn't released simply expires.
    public func releaseNameplate(_ n: Nameplate) async {
        _ = await post(["op": "nameplate.release", "nameplate": n.number, "token": n.token])
    }

    private func post(_ obj: [String: Any]) async -> [String: Any]? {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, _) = try? await session.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

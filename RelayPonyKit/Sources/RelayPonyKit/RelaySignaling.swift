//
//  RelaySignaling.swift
//  RelayPonyKit
//
//  The relay-backed signaling channel for WAN-direct. Turns PonyDirect signals into SignalBlob
//  lines and ships each through the RelayPony signaling relay, to the peer's inbox or handle, and
//  polls the relay for blobs addressed to this device. The relay only brokers this ~1 KB handshake;
//  the file transfer is peer-to-peer over the punched socket unless the relay-forward fallback is
//  needed, and even then it only carries ciphertext.
//

import Foundation
import PonyDirect

public enum RelayConfig {
    private static let defaultsKey = "relayBaseURL"
    public static let fallback = URL(string: "https://relaypony.app")!

    /// Base URL of the relay that hosts /api/signal. Backed by UserDefaults so it is
    /// concurrency-safe (a computed property, not mutable global state) and persists the
    /// self-host override the user can set in Settings.
    public static var baseURL: URL {
        get {
            if let s = UserDefaults.standard.string(forKey: defaultsKey),
               !s.isEmpty, let u = URL(string: s) { return u }
            return fallback
        }
        set { UserDefaults.standard.set(newValue.absoluteString, forKey: defaultsKey) }
    }

    /// Reset to the default relay.
    public static func resetBaseURL() { UserDefaults.standard.removeObject(forKey: defaultsKey) }
}

// @unchecked Sendable: all stored properties are immutable (let) and URLSession is thread-safe,
// so this can safely cross actor boundaries (the model polls it from a background hop).
public final class RelaySignaling: PonyDirectSignaling, @unchecked Sendable {

    private let selfHandle: String
    private let endpoint: URL
    private let session: URLSession

    private let statsLock = NSLock()
    private var sentCount = 0
    private var recvCount = 0
    private var errCount = 0

    /// Live relay counters for on-device diagnostics.
    public var stats: String {
        statsLock.lock(); defer { statsLock.unlock() }
        return "relay: sent=\(sentCount) recv=\(recvCount) httpErr=\(errCount)"
    }
    private func bump(sent: Int = 0, recv: Int = 0, err: Int = 0) {
        statsLock.lock(); sentCount += sent; recvCount += recv; errCount += err; statsLock.unlock()
    }

    /// Marks a polled line that carries a sealed blob: this prefix, then the relay's base64.
    public static let sealedLinePrefix = "RPS2."

    /// 4.0: seals an outgoing blob (SealedSignal.seal). Nil keeps the 2.x plaintext behaviour.
    private let sealer: (@Sendable (SignalBlob) -> Data?)?
    /// True once a peer has been seen sending sealed blobs, so it no longer gets a plaintext copy.
    private let sealedPeer: @Sendable (String) -> Bool

    /// 4.0: peer routes and relay clients for private inboxes (PROTOCOL_v3.md section 5.1).
    private let routing: InboxRouting?

    public init(selfHandle: String,
                relayBase: URL = RelayConfig.baseURL,
                session: URLSession = .shared,
                sealer: (@Sendable (SignalBlob) -> Data?)? = nil,
                sealedPeer: @escaping @Sendable (String) -> Bool = { _ in false },
                routing: InboxRouting? = nil) {
        self.selfHandle = selfHandle
        self.endpoint = relayBase.appendingPathComponent("api/signal")
        self.session = session
        self.sealer = sealer
        self.sealedPeer = sealedPeer
        self.routing = routing
    }

    /// Post an already-sealed message (an inbox announcement, say) to `peerID`: to its inbox when
    /// known, otherwise to its handle on this relay.
    public func sendRaw(_ sealed: Data, toPeer peerID: String) {
        if let routing, let r = routing.routes.route(for: peerID) {
            let client = routing.client(for: r.relay)
            Task { try? await client.mboxSend(r.inboxId, payload: sealed) }
            return
        }
        post(["op": "send", "to": peerID, "payload": sealed.base64EncodedString()])
    }

    // MARK: - Outbound (PonyDirectSignaling)

    public func sendSignal(_ signal: PonyDirectSignal, toPeer peerID: String) {
        let candidates = signal.kind == .ice ? [signal.candidate].compactMap { $0 } : signal.candidates
        guard let kind = SignalBlob.Kind(rawValue: signal.kind.rawValue) else { return }
        let blob = SignalBlob(kind: kind, from: selfHandle, to: peerID,
                              sessionNonce: signal.sessionNonce, candidates: candidates)

        // A peer we have an inbox for is 4.0 by definition: sealed, to its inbox, and nothing else.
        if let routing, let r = routing.routes.route(for: peerID), let sealer, let sealed = sealer(blob) {
            let client = routing.client(for: r.relay)
            bump(sent: 1)
            Task { try? await client.mboxSend(r.inboxId, payload: sealed) }
            return
        }

        // Sealed first, so a 4.0 receiver marks this device before it reaches the plaintext copy.
        var sealedSent = false
        if let sealer, let sealed = sealer(blob) {
            bump(sent: 1)
            post(["op": "send", "to": peerID, "payload": sealed.base64EncodedString()])
            sealedSent = true
        }
        // Plaintext RPS1 only for peers not yet known to read sealed blobs (2.x/3.x, or a 4.0 peer
        // not heard from since upgrading). An older receiver silently skips the sealed copy.
        if sealedSent && sealedPeer(peerID) { return }
        let payload = Data(blob.encode().utf8).base64EncodedString()
        bump(sent: 1)
        post(["op": "send", "to": peerID, "payload": payload])
    }

    // MARK: - Inbound

    /// Poll the relay for blobs addressed to this device; returns the decoded RPS1 lines.
    public func poll() async -> [String] {
        guard let body = try? JSONSerialization.data(withJSONObject: ["op": "poll", "for": selfHandle]) else { return [] }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blobs = obj["blobs"] as? [String] else { bump(err: 1); return [] }
        if !blobs.isEmpty { bump(recv: blobs.count) }
        return blobs.compactMap { raw -> String? in
            guard let bytes = Data(base64Encoded: raw) else { return nil }
            // A sealed blob is a binary age file; keep it as base64 behind a marker prefix.
            if SealedSignal.isSealed(bytes) { return Self.sealedLinePrefix + raw }
            return String(data: bytes, encoding: .utf8)
        }
    }

    /// The sealed age bytes behind a polled `sealedLinePrefix` line, or nil for a plaintext line.
    public func sealedPayload(_ line: String) -> Data? {
        guard line.hasPrefix(Self.sealedLinePrefix) else { return nil }
        return Data(base64Encoded: String(line.dropFirst(Self.sealedLinePrefix.count)))
    }

    /// Decode one polled blob and hand it to the path. Ignores blobs not addressed here.
    public func importBlob(_ text: String, into wan: PonyDirectWan) throws {
        try importSignal(try SignalBlob.decode(text), into: wan)
    }

    /// Hand an already-decoded (or unsealed and authenticated) blob to the path.
    public func importSignal(_ b: SignalBlob, into wan: PonyDirectWan) throws {
        guard b.to == selfHandle else { throw SignalBlob.BlobError.malformed("blob not addressed to this device") }
        let signal: PonyDirectSignal
        switch b.kind {
        case .ice:
            signal = PonyDirectSignal(kind: .ice, candidate: b.candidates.first)
        case .offer, .answer:
            guard let k = PonyDirectSignal.Kind(rawValue: b.kind.rawValue) else { return }
            signal = PonyDirectSignal(kind: k, candidates: b.candidates, sessionNonce: b.sessionNonce)
        }
        wan.handleSignal(signal, fromPeer: b.from)
    }

    // MARK: - HTTP

    private func post(_ obj: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        session.dataTask(with: req).resume()
    }
}

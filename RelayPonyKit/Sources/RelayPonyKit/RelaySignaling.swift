//
//  RelaySignaling.swift
//  RelayPonyKit
//
//  The relay-backed signaling channel for WAN-direct. Seals each PonyDirect signal and posts it to
//  the peer's private inbox on the peer's relay. The relay only brokers this handshake; the file
//  transfer is peer-to-peer over the punched socket unless the relay-forward fallback is needed,
//  and even then it only carries ciphertext.
//
//  5.0 sends nothing in the clear and nothing to an `age1` handle address (PROTOCOL_v4.md section
//  7.1). A peer with no known inbox can't be reached over the internet until it is paired again.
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

// @unchecked Sendable: the stored properties are immutable apart from the counters, which are
// locked, so this can safely cross actor boundaries (PonyDirect calls it from its own thread).
public final class RelaySignaling: PonyDirectSignaling, @unchecked Sendable {

    private let selfHandle: String

    private let statsLock = NSLock()
    private var sentCount = 0
    private var errCount = 0

    /// Live relay counters for on-device diagnostics.
    public var stats: String {
        statsLock.lock(); defer { statsLock.unlock() }
        return "relay: sent=\(sentCount) err=\(errCount)"
    }
    private func bump(sent: Int = 0, err: Int = 0) {
        statsLock.lock(); sentCount += sent; errCount += err; statsLock.unlock()
    }

    /// Seals an outgoing blob (SealedSignal.seal).
    private let sealer: @Sendable (SignalBlob) -> Data?

    /// Peer routes and relay clients for private inboxes (PROTOCOL_v3.md section 5.1). Without
    /// one, nothing can be sent.
    private let routing: InboxRouting?

    public init(selfHandle: String,
                sealer: @escaping @Sendable (SignalBlob) -> Data?,
                routing: InboxRouting?) {
        self.selfHandle = selfHandle
        self.sealer = sealer
        self.routing = routing
    }

    /// Post an already-sealed message (an inbox announcement, say) to `peerID`'s inbox. Dropped
    /// when no inbox is known for it.
    public func sendRaw(_ sealed: Data, toPeer peerID: String) {
        guard let routing, let r = routing.routes.route(for: peerID) else { bump(err: 1); return }
        let client = routing.client(for: r.relay)
        bump(sent: 1)
        Task { try? await client.mboxSend(r.inboxId, payload: sealed) }
    }

    // MARK: - Outbound (PonyDirectSignaling)

    public func sendSignal(_ signal: PonyDirectSignal, toPeer peerID: String) {
        let candidates = signal.kind == .ice ? [signal.candidate].compactMap { $0 } : signal.candidates
        guard let kind = SignalBlob.Kind(rawValue: signal.kind.rawValue) else { return }
        let blob = SignalBlob(kind: kind, from: selfHandle, to: peerID,
                              sessionNonce: signal.sessionNonce, candidates: candidates)
        guard let sealed = sealer(blob) else { bump(err: 1); return }
        sendRaw(sealed, toPeer: peerID)
    }

    // MARK: - Inbound

    /// Hand an unsealed and authenticated blob to the path. Refuses one not addressed here.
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
}

//
//  RelayStreamChannel.swift
//  RelayPonyKit
//
//  The relay-forward fallback for the reliable stream: used ONLY when a direct hole-punch is
//  impossible (typically one peer on carrier-grade NAT). It drives a PonyDirectStreamEngine — the
//  same ARQ + congestion control the direct path uses — but ships the engine's datagrams over HTTPS
//  through the RelayPony relay instead of the punched UDP socket. The datagrams are the exact same
//  end-to-end-authenticated stream frames, so the relay only ever sees ciphertext.
//
//  No signaling exchange is needed: both peers derive the same per-pair session nonce from their
//  sorted handles, and both already hold the shared pair key. One side writes, the other receives;
//  each runs its own engine and both poll/post so acks flow back. The engine's reliability tolerates
//  the added HTTP latency.
//

import Foundation
import CryptoKit
import PonyDirect

public final class RelayStreamChannel: @unchecked Sendable {

    private final class OutBox {
        private let lock = NSLock()
        private var items: [Data] = []
        func push(_ d: Data) { lock.lock(); items.append(d); lock.unlock() }
        func drain() -> [Data] { lock.lock(); defer { lock.unlock() }; let x = items; items = []; return x }
    }

    private let engine: PonyDirectStreamEngine
    private let selfHandle: String
    private let peerHandle: String
    private let sessionHex: String
    private let endpoint: URL
    private let net: URLSession
    private let q = DispatchQueue(label: "relaypony.relaystream")
    private let outBox = OutBox()
    private var running = false
    private var recvBuffer = Data()
    private var recvDone = false
    private var sendDone = false

    /// bytes received so far (receiver side)
    public var onProgress: (@Sendable (Int) -> Void)?
    /// full received payload once the stream completes (receiver side)
    public var onComplete: (@Sendable (Data) -> Void)?
    /// fires once the sent stream is fully acknowledged (sender side)
    public var onSendComplete: (@Sendable () -> Void)?
    /// the receive was cut off because the spool hit a ceiling (receiver side)
    public var onFailed: (@Sendable (Error) -> Void)?
    /// When set before start(), received bytes go to this disk spool instead of memory (4.0), and
    /// onComplete is called with empty Data; the caller reads the spool.
    public var spool: WanSpool?

    /// 4.0: the relay the peer polls; datagrams go there, this side fetches from `relayBase`.
    private let peerEndpoint: URL

    public init(pairKey: Data, selfHandle: String, peerHandle: String, relayBase: URL = RelayConfig.baseURL,
                peerRelayBase: URL? = nil, net: URLSession = .shared) {
        self.selfHandle = selfHandle
        self.peerHandle = peerHandle
        self.endpoint = relayBase.appendingPathComponent("api/signal")
        self.peerEndpoint = (peerRelayBase ?? relayBase).appendingPathComponent("api/signal")
        self.net = net
        // Deterministic per-pair session nonce: both sides compute the same value.
        let lo = min(selfHandle, peerHandle), hi = max(selfHandle, peerHandle)
        var h = SHA256()
        h.update(data: Data(lo.utf8)); h.update(data: Data([0])); h.update(data: Data(hi.utf8))
        h.update(data: Data("relaypony/relay-stream/v1".utf8))
        let nonce = Data(h.finalize().prefix(16))
        self.sessionHex = nonce.map { String(format: "%02x", $0) }.joined()
        let outBox = self.outBox
        self.engine = PonyDirectStreamEngine(pairKey: pairKey, sessionNonce: nonce, onDatagram: { d in outBox.push(d) })
    }

    /// Queue the whole payload to send (sender side), then run the loop to push it out.
    public func send(_ data: Data) {
        q.sync { engine.write(data); engine.finishSending() }
        start()
    }

    /// Append to the outbound stream (4.0 streaming sends). Safe from any thread; returns at once.
    /// See sendBufferedBytes() for backpressure.
    public func write(_ bytes: Data) {
        q.sync { engine.write(bytes) }
        start()
    }

    /// End the outbound stream once everything written so far is sent.
    public func finishSending() {
        q.sync { engine.finishSending() }
        start()
    }

    /// Outbound bytes not yet acknowledged.
    public func sendBufferedBytes() -> Int64 { q.sync { engine.sendBufferedBytes() } }

    /// Start the drive loop (receiver side calls this to begin listening).
    public func start() {
        q.sync { if running { return }; running = true }
        Task { [weak self] in await self?.loop() }
    }

    public func stop() { q.sync { running = false } }

    private func nowMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    private func loop() async {
        while q.sync(execute: { running }) {
            // 1. advance the engine and collect any datagrams it wants to send
            q.sync { engine.tick(nowMs()) }
            let out = outBox.drain()
            if !out.isEmpty {
                let all = out.map { $0.base64EncodedString() }
                var i = 0
                while i < all.count {
                    let batch = Array(all[i ..< min(i + 64, all.count)])
                    _ = await postJSON(["op": "data", "to": peerHandle, "session": sessionHex, "chunks": batch], to: peerEndpoint)
                    i += 64
                }
            }
            // 2. pull inbound datagrams and feed them in
            if let obj = await postJSON(["op": "fetch", "for": selfHandle, "session": sessionHex]),
               let chunks = obj["chunks"] as? [String], !chunks.isEmpty {
                q.sync {
                    for c in chunks { if let d = Data(base64Encoded: c) { engine.onWireDatagram(nowMs(), d) } }
                }
            }
            // 3. drain received bytes + check completion (on the engine queue)
            var progress: Int? = nil
            var finished: Data? = nil
            var sent = false
            var failure: Error? = nil
            q.sync {
                let r = engine.read(1 << 20)
                if !r.isEmpty {
                    if let spool {
                        do { try spool.write(r); progress = Int(clamping: spool.size) }
                        catch { failure = error; running = false }
                    } else {
                        recvBuffer.append(r); progress = recvBuffer.count
                    }
                }
                if failure != nil { return }
                if !recvDone && engine.recvComplete() { recvDone = true; finished = recvBuffer }
                if !sendDone && engine.sendComplete() { sendDone = true; sent = true }
            }
            if let failure { onFailed?(failure); break }
            if let p = progress { onProgress?(p) }
            if let f = finished { onComplete?(f) }
            if sent {
                // The sender emits FIN only once every chunk is acknowledged, which is the same
                // moment it reports complete. Ship the FIN before saying so: the owner stops this
                // channel on completion, and without the FIN the receiver holds all the bytes but
                // never finishes.
                await sendFin()
                onSendComplete?()
            }
            if recvDone && sendDone { q.sync { running = false } }
            try? await Task.sleep(nanoseconds: 60_000_000)   // ~60 ms between rounds
        }
    }

    /** Emit the FIN and get it onto the relay, retrying a couple of times if the relay doesn't answer. */
    private func sendFin() async {
        for attempt in 0..<3 {
            q.sync { engine.tick(nowMs()) }
            let out = outBox.drain()
            if out.isEmpty { return }
            let all = out.map { $0.base64EncodedString() }
            var ok = true
            var i = 0
            while i < all.count {
                let batch = Array(all[i ..< min(i + 64, all.count)])
                if await postJSON(["op": "data", "to": peerHandle, "session": sessionHex, "chunks": batch], to: peerEndpoint) == nil { ok = false }
                i += 64
            }
            if ok { return }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
    }

    private func postJSON(_ obj: [String: Any], to url: URL? = nil) async -> [String: Any]? {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        var req = URLRequest(url: url ?? endpoint)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, _) = try? await net.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json
    }
}

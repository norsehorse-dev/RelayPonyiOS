//
//  WanTransfer.swift
//  RelayPonyKit
//
//  Real file transfer over the WAN-direct path, for devices that are paired but not on the same
//  LAN. It reuses the entire on-wire session (manifest + one age stream per file) unchanged: the
//  whole transfer is serialized to a single blob with `Session.send` in its v1 monologue form
//  (`reverseIn: nil`), shipped over the reliable stream, and replayed into `Session.receive`
//  (`reverseOut: nil`) on the far side. So the crypto, framing and file handling are identical to
//  the LAN path — only the pipe is different.
//
//  The pipe is chosen automatically per peer: a direct PonyDirect hole-punched stream when one can
//  be made, and the relay-forward fallback (RelayStreamChannel, E2E-encrypted, relay sees only
//  ciphertext) when it can't. Both sides run the same 12 s fallback timer and, on the relay path,
//  derive the same per-pair session nonce from their sorted handles, so no extra signaling is
//  needed: an incoming PonyDirect offer from a *paired* peer is the only trigger the receiver needs.
//
//  4.0: neither end holds the transfer in memory any more. The receiver spools to disk, and the
//  sender encrypts from disk into the stream as it goes (BackpressureWriter), waiting on the
//  stream's acknowledgements so it never holds more than a few megabytes. The wire format is
//  unchanged.
//
//  @MainActor: PonyDirect delivers delegate callbacks on a background thread; the proxy hops back
//  onto the main actor before touching any state here. The blocking Session serialize/replay runs
//  on a background queue and hops results back the same way.
//

import Foundation
import Combine
import CryptoKit
import PonyDirect
import AgePonyCore

@MainActor
public final class WanTransfer: ObservableObject {

    /// Everything the app needs to file a completed WAN receive into its inbox.
    public struct ReceivedBatch: Sendable {
        public let peerHandle: String
        public let senderName: String
        public let senderHandle: String
        public let files: [TransferRunner.ReceivedFileInfo]
    }

    // MARK: Published UI state

    /// Per-peer send status line, keyed by the peer's age handle (e.g. "Connecting…", "Sending…",
    /// "Sent", "Send failed: …"). Drives the WAN rows in the Send screen.
    @Published public private(set) var sendStatusByPeer: [String: String] = [:]
    /// True for a peer while a send is in flight (drives the row's spinner).
    @Published public private(set) var sendingPeers: Set<String> = []
    /// True while the receiver is listening for incoming WAN transfers.
    @Published public private(set) var receiveActive = false
    /// A short status line for the Receive screen's WAN state.
    @Published public private(set) var receiveStatus = ""

    // MARK: Callbacks

    /// Fires when a WAN receive completes; the app records the files into its inbox.
    public var onReceived: (@MainActor (ReceivedBatch) -> Void)?
    /// Fires when a send finishes (success or failure). The app can clear staged files on success.
    public var onSendFinished: (@MainActor (_ peerHandle: String, _ success: Bool) -> Void)?

    /// Where a send to one peer has got to, for the transfer screen.
    public enum SendPhase: Equatable, Sendable { case connecting, direct, relay, sent, failed, cancelled }
    /// Fires as a send moves through its phases.
    public var onSendPhase: (@MainActor (_ peerHandle: String, _ phase: SendPhase) -> Void)?
    /// Fires a few times a second with the share of the files handed to the stream (0...1).
    public var onSendProgress: (@MainActor (_ peerHandle: String, _ fraction: Double) -> Void)?

    // MARK: Config

    private let myScalar: Data
    private let myHandle: String
    private let identitySecretKey: String
    private let deviceName: String
    private let saveDirectory: () -> URL
    private let isPinned: (String) -> Bool

    private let signaling: RelaySignaling
    private var wan: PonyDirectWan?
    private let proxy = DelegateProxy()
    private var pollTask: Task<Void, Never>?

    private let fallbackNanos: UInt64 = 12_000_000_000

    /// Largest WAN send. Sends stream from disk (4.0), so this is no longer a memory limit: it is the
    /// receiver's per-transfer ceiling, refused up front. Same as Android.
    public static let maxWanSendBytes: Int64 = TransferLimits.maxTransferBytes

    private let sealedPeers: SealedPeerStore

    /// 4.0 private inboxes (PROTOCOL_v3.md section 5). Nil keeps 2.x behaviour.
    private let routing: InboxRouting?

    /// A sealed message from this device's inbox (or handle queue) that isn't signaling: pairing
    /// requests and ACKs and inbox announcements, as plaintext. The app hands these to PairingService.
    public var onInboxMessage: (@MainActor (String) -> Void)?

    /// 5.0: this device's hybrid identity (`AGE-SECRET-KEY-PQ-1...`), set by the app. With it,
    /// sealed inbox messages open whether they were sealed to the age1 handle or the hybrid key.
    public var pqIdentitySecret: String?

    /// 5.0: each paired device's post-quantum state (PROTOCOL_v4.md section 6). The default treats
    /// every peer as a 4.x device.
    private let pq: PqLink

    /// 5.0: a send was held back, either because the key exchange with this peer isn't finished
    /// (`.pending`; the app pushes it along) or because the user requires post-quantum and the peer
    /// is a 4.x device (`.classic`). Called after the send is reported failed.
    public var onPqBlocked: (@MainActor (String, PqMode) -> Void)?

    /// Keep polling while the pair sheet is up.
    private var held = false

    // MARK: Per-peer jobs

    private final class SendJob {
        let files: [TransferRunner.OutgoingFileSpec]
        let senderName: String
        let senderHandle: String
        var shipping = false          // handed to a pipe (direct or relay)
        var finished = false
        var usingRelay = false
        var fallback: Task<Void, Never>?
        var relay: RelayStreamChannel?
        /// Set when the job ends for any reason; the producer stops at its next write.
        let cancel = CancelFlag()
        init(files: [TransferRunner.OutgoingFileSpec], senderName: String, senderHandle: String) {
            self.files = files
            self.senderName = senderName
            self.senderHandle = senderHandle
        }
    }

    /// A flag the main actor sets and the producer thread reads.
    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// The stream a producer writes into (direct or relay), carried to the producer thread.
    private final class StreamPipe: @unchecked Sendable {
        let write: (Data) -> Void
        let buffered: () -> Int64
        let finish: () -> Void
        init(write: @escaping (Data) -> Void, buffered: @escaping () -> Int64, finish: @escaping () -> Void) {
            self.write = write
            self.buffered = buffered
            self.finish = finish
        }
    }

    private final class RecvJob {
        var spool: WanSpool?          // direct-path accumulation, on disk (4.0)
        var aborted = false           // a ceiling was hit; drop the rest of this stream
        var finished = false
        var usingRelay = false
        var fallback: Task<Void, Never>?
        var relay: RelayStreamChannel?
    }

    private var sendJobs: [String: SendJob] = [:]
    private var recvJobs: [String: RecvJob] = [:]

    // MARK: Init

    public init(myScalar: Data,
                myHandle: String,
                identitySecretKey: String,
                deviceName: String,
                saveDirectory: @escaping () -> URL,
                isPinned: @escaping (String) -> Bool,
                stunHost: String = "api.carrierpony.com",
                stunPort: UInt16 = 3478,
                sealedPeers: SealedPeerStore = .shared,
                routing: InboxRouting? = nil,
                pq: PqLink = .none) {
        self.pq = pq
        self.myScalar = myScalar
        self.myHandle = myHandle
        self.identitySecretKey = identitySecretKey
        self.deviceName = deviceName
        self.saveDirectory = saveDirectory
        self.isPinned = isPinned
        self.sealedPeers = sealedPeers
        self.routing = routing
        let scalar = myScalar
        let handle = myHandle
        self.signaling = RelaySignaling(
            selfHandle: myHandle,
            sealer: { blob in try? SealedSignal.seal(blob, myScalar: scalar, myHandle: handle, pq: pq) },
            sealedPeer: { peer in sealedPeers.contains(peer) },
            routing: routing
        )
        WanSpool.sweep()
        let keys = PonyPeerKeyProvider(myScalar: myScalar, myHandle: myHandle, pq: pq)
        self.wan = try? PonyDirectWan(stun: .init(host: stunHost, port: stunPort),
                                      keys: keys, signaling: signaling)

        proxy.onState = { @Sendable [weak self] peer, s in
            Task { @MainActor in self?.handleState(peer: peer, state: s) }
        }
        proxy.onStreamBytes = { @Sendable [weak self] peer, d in
            Task { @MainActor in self?.handleStreamBytes(peer: peer, bytes: d) }
        }
        proxy.onStreamRecvDone = { @Sendable [weak self] peer in
            Task { @MainActor in self?.handleStreamReceiveComplete(peer: peer) }
        }
        proxy.onStreamSendDone = { @Sendable [weak self] peer, ok in
            Task { @MainActor in self?.handleStreamSendComplete(peer: peer, success: ok) }
        }
        wan?.delegate = proxy
    }

    // MARK: - Receive

    /// Begin listening for incoming WAN transfers. Safe to call repeatedly (e.g. from the Receive
    /// tab's onAppear). Only offers from *paired* peers are accepted.
    public func startReceiving() {
        guard !receiveActive else { return }
        receiveActive = true
        receiveStatus = String(localized: "Ready to receive over the internet")
        startPolling()
    }

    /// Stop listening. In-flight receives are allowed to finish.
    public func stopReceiving() {
        receiveActive = false
        stopPollingIfIdle()
    }

    // MARK: - Send

    /// Send `files` to a paired peer identified by its age handle, over the internet. Picks the
    /// direct path when a hole-punch succeeds within the window, else the relay fallback.
    public func sendWAN(files: [TransferRunner.OutgoingFileSpec],
                        toPeerHandle peer: String,
                        senderName: String,
                        senderHandle: String) {
        guard wan != nil else {
            sendStatusByPeer[peer] = String(localized: "WAN is unavailable on this device.")
            onSendPhase?(peer, .failed)
            return
        }
        guard sendJobs[peer] == nil else {
            sendStatusByPeer[peer] = String(localized: "A transfer to this device is already in progress.")
            onSendPhase?(peer, .failed)
            return
        }
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total <= Self.maxWanSendBytes else {
            sendStatusByPeer[peer] = String(localized: "Too large to send in one transfer (over 64 GB).")
            onSendPhase?(peer, .failed)
            onSendFinished?(peer, false)
            return
        }
        // 5.0: a device that has sent a hybrid key is never sent to on the 4.x forms. Until the
        // exchange with it finishes, the send waits for the user to try again.
        let mode = pq.mode(peer)
        if mode == .pending || (mode == .classic && pq.requirePq) {
            sendStatusByPeer[peer] = mode == .pending
                ? String(localized: "Still setting up post-quantum keys with that device. Try again in a moment.")
                : String(localized: "That device isn't on RelayPony 5 yet, and this device requires post-quantum.")
            onSendPhase?(peer, .failed)
            onSendFinished?(peer, false)
            onPqBlocked?(peer, mode)
            return
        }
        guard (try? X25519Recipient(ageRecipient: peer)) != nil else {
            sendStatusByPeer[peer] = String(localized: "Couldn't prepare files: not a valid device key")
            onSendPhase?(peer, .failed)
            onSendFinished?(peer, false)
            return
        }
        sendingPeers.insert(peer)
        // Nothing is encrypted yet: the files are read and encrypted while they are sent.
        beginSend(peer: peer, job: SendJob(files: files, senderName: senderName, senderHandle: senderHandle))
    }

    /// True while a WAN send to `peer` is in progress.
    public func isSending(to peer: String) -> Bool { sendJobs[peer] != nil }

    /// Stop the send to `peer`. The receiver sees the stream end and drops it.
    public func cancelSend(peer: String) {
        finishSend(peer: peer, success: false, cancelled: true)
    }

    /// Counts bytes handed to the stream and says when the share moved enough to report.
    private final class ByteCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let total: Int64
        private var sent: Int64 = 0
        private var last = -1.0
        init(total: Int64) { self.total = max(1, total) }
        func add(_ n: Int) -> Double? {
            lock.lock(); defer { lock.unlock() }
            sent += Int64(n)
            let f = min(1, Double(sent) / Double(total))
            if f - last >= 0.01 { last = f; return f }
            return nil
        }
    }

    // MARK: - Streaming producer (background)

    /// Encrypt the job's files into `pipe` on a background thread, waiting on the stream's
    /// acknowledgements so memory stays bounded however large the files are (4.0). Any failure (a
    /// file that can't be read, a peer that stops acknowledging) ends the send as failed.
    private func produce(peer: String, job: SendJob, pipe: StreamPipe) {
        let files = job.files
        let name = job.senderName
        let handle = job.senderHandle
        let cancel = job.cancel
        let counter = ByteCounter(total: files.reduce(Int64(0)) { $0 + $1.size })
        let pq = self.pq
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                // 5.0: to the hybrid key when the pair is post-quantum, else to the handle (a 4.x peer).
                let recipient: any AgeRecipient
                if pq.mode(peer) == .ready, let peerPq = pq.peerPq(peer) {
                    recipient = try PqPair.recipient(pqPublicKey: peerPq)
                } else {
                    recipient = try X25519Recipient(ageRecipient: peer)
                }
                let counted: (Data) -> Void = { data in
                    pipe.write(data)
                    if let f = counter.add(data.count) {
                        Task { @MainActor in self?.onSendProgress?(peer, f) }
                    }
                }
                let out = BackpressureWriter(sink: counted, buffered: pipe.buffered, cancelled: { cancel.isSet })
                let outgoing = files.map { OutgoingFile(name: $0.name, mime: $0.mime, size: $0.size, url: $0.url) }
                try Session.send(
                    recipients: [recipient],
                    deviceName: name,
                    senderRecipientHandle: handle,
                    files: outgoing,
                    out: out,
                    peerMaxWire: 1,        // v1 monologue: one-directional, no reverse HELLO needed
                    reverseIn: nil
                )
                try out.flush()
                if !cancel.isSet { pipe.finish() }
            } catch {
                if cancel.isSet { return }
                Task { @MainActor in self?.finishSend(peer: peer, success: false) }
            }
        }
    }

    private func beginSend(peer: String, job: SendJob) {
        guard let wan else { return }
        sendJobs[peer] = job
        sendStatusByPeer[peer] = String(localized: "Connecting…")
        onSendPhase?(peer, .connecting)
        startPolling()
        if let routing, !routing.peerUsesMyInbox(peer) { announceInbox(to: peer) }

        // Clear any session left over from a previous transfer (send OR receive) so open()
        // builds a fresh initiator session instead of reusing a finished one — open() no-ops
        // when a session already exists.
        wan.close(peer: peer)
        // The sender always initiates; the receiver auto-responds when the offer arrives via
        // handleSignal. (Tying the role to handle order would deadlock when the sender sorts
        // higher: it would open as responder and wait for an offer that is never sent.)
        wan.open(peer: peer, as: .initiator)

        job.fallback = Task { [weak self] in
            try? await Task.sleep(nanoseconds: self?.fallbackNanos ?? 12_000_000_000)
            guard let self, let job = self.sendJobs[peer], !job.shipping else { return }
            self.shipViaRelay(peer: peer)
        }
    }

    private func shipDirect(peer: String) {
        guard let wan, let job = sendJobs[peer], !job.shipping else { return }
        job.shipping = true
        job.fallback?.cancel()
        sendStatusByPeer[peer] = String(localized: "Sending…")
        onSendPhase?(peer, .direct)
        wan.openStream(toPeer: peer)
        produce(peer: peer, job: job, pipe: StreamPipe(
            write: { [wan] in wan.writeStream($0, toPeer: peer) },
            buffered: { [wan] in wan.streamSendBufferedBytes(toPeer: peer) },
            finish: { [wan] in wan.finishStream(toPeer: peer) }
        ))
    }

    private func shipViaRelay(peer: String) {
        guard let job = sendJobs[peer], !job.shipping,
              let key = PonyPeerKeyProvider(myScalar: myScalar, myHandle: myHandle, pq: pq).pairKey(forPeer: peer) else { return }
        job.shipping = true
        job.usingRelay = true
        sendStatusByPeer[peer] = String(localized: "Sending via relay…")
        onSendPhase?(peer, .relay)
        let ch = RelayStreamChannel(pairKey: key, selfHandle: myHandle, peerHandle: peer, peerRelayBase: peerRelayBase(peer))
        ch.onSendComplete = { @Sendable [weak self] in
            Task { @MainActor in self?.finishSend(peer: peer, success: true) }
        }
        job.relay = ch
        produce(peer: peer, job: job, pipe: StreamPipe(
            write: { ch.write($0) },
            buffered: { ch.sendBufferedBytes() },
            finish: { ch.finishSending() }
        ))
    }

    private func finishSend(peer: String, success: Bool, cancelled: Bool = false) {
        guard let job = sendJobs[peer], !job.finished else { return }
        job.finished = true
        job.cancel.set()
        job.fallback?.cancel()
        job.relay?.stop()
        sendJobs[peer] = nil
        sendingPeers.remove(peer)
        wan?.close(peer: peer)   // fresh session for the next transfer to this peer
        sendStatusByPeer[peer] = success
            ? String(localized: "Sent")
            : (cancelled ? String(localized: "Stopped") : String(localized: "Send failed"))
        onSendPhase?(peer, success ? .sent : (cancelled ? .cancelled : .failed))
        onSendFinished?(peer, success)
        stopPollingIfIdle()
    }

    // MARK: - Delegate handling (main actor)

    private func handleState(peer: String, state: String) {
        if state.lowercased() == "connected" {
            // A direct path is up. Ship any pending send; a pending receive just waits for bytes.
            if let job = sendJobs[peer], !job.shipping { shipDirect(peer: peer) }
            if let rj = recvJobs[peer] { rj.fallback?.cancel() }
        }
    }

    private func handleStreamBytes(peer: String, bytes: Data) {
        // Bytes only arrive from a paired peer we accepted; ensure a receive job exists.
        let rj = recvJobs[peer] ?? {
            let j = RecvJob(); recvJobs[peer] = j; return j
        }()
        if rj.aborted || rj.finished { return }
        do {
            if rj.spool == nil { rj.spool = try WanSpool(limits: receiveLimits()) }
            try rj.spool?.write(bytes)
        } catch {
            abortReceive(peer: peer, error: error)
        }
    }

    private func handleStreamReceiveComplete(peer: String) {
        guard let rj = recvJobs[peer], !rj.finished else { return }
        rj.finished = true
        rj.fallback?.cancel()
        recvJobs[peer] = nil
        if rj.aborted { return }
        do {
            let spool = try rj.spool ?? WanSpool(limits: receiveLimits())
            let url = try spool.finish()
            decodeAndFile(peer: peer, spoolURL: url)
        } catch {
            rj.spool?.discard()
            receiveStatus = String(localized: "Receive failed: \(error.localizedDescription)")
            stopPollingIfIdle()
        }
    }

    /// A spool hit a ceiling mid-stream: end this receive, drop the session, report it.
    private func abortReceive(peer: String, error: Error) {
        if let rj = recvJobs[peer] {
            rj.aborted = true
            rj.finished = true
            rj.fallback?.cancel()
            rj.spool?.discard()
            rj.relay?.stop()
            rj.relay?.spool?.discard()
            recvJobs[peer] = nil
        }
        wan?.close(peer: peer)
        receiveStatus = String(localized: "Receive failed: \(error.localizedDescription)")
        stopPollingIfIdle()
    }

    /// Receive ceilings, with free space measured where received files land.
    private func receiveLimits() -> TransferLimits {
        TransferLimits.forDevice(directory: saveDirectory())
    }

    private func handleStreamSendComplete(peer: String, success: Bool) {
        finishSend(peer: peer, success: success)
    }

    // MARK: - Receive decode (background)

    private func decodeAndFile(peer: String, spoolURL: URL) {
        receiveStatus = String(localized: "Receiving…")
        let secret = identitySecretKey
        let pqSecret = pqIdentitySecret
        let dir = saveDirectory()
        let myName = deviceName
        let myHandleLocal = myHandle
        let limits = receiveLimits()
        Task.detached { [weak self] in
            defer { try? FileManager.default.removeItem(at: spoolURL) }
            do {
                let identity = try DeviceOpenIdentity(identitySecretKey: secret, pqIdentitySecret: pqSecret)
                guard let consumer = InputStream(url: spoolURL) else {
                    throw SessionError.fileIO("cannot reopen the received data")
                }
                consumer.open()
                defer { consumer.close() }
                let sink = DiskFileSink(directory: dir)
                let result = try Session.receive(
                    identity: identity,
                    input: consumer,
                    sink: sink,
                    reverseOut: nil,
                    deviceName: myName,
                    recipientHandle: myHandleLocal,
                    limits: limits
                )
                let batch = ReceivedBatch(peerHandle: peer,
                                          senderName: result.senderName,
                                          senderHandle: result.senderHandle,
                                          files: sink.written)
                await MainActor.run {
                    self?.receiveStatus = String(format: NSLocalizedString("status.received", comment: ""), batch.files.count, batch.senderName)
                    self?.onReceived?(batch)
                    self?.stopPollingIfIdle()
                }
            } catch {
                await MainActor.run {
                    self?.receiveStatus = String(localized: "Receive failed: \(error.localizedDescription)")
                    self?.stopPollingIfIdle()
                }
            }
        }
    }

    // MARK: - Polling

    private func startPolling() {
        guard pollTask == nil, let wan else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let blobs = await self.signaling.poll()
                await MainActor.run { self.ingest(blobs: blobs, wan: wan) }
                if let routing = self.routing, await routing.relayHasMailboxes() {
                    let inboxed = await routing.client(for: routing.myRelay()).mboxPoll(routing.myInboxId)
                    await MainActor.run { for b in inboxed { self.handleSealed(b, viaInbox: true, wan: wan) } }
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    /// Feed inbound signaling blobs to the path, but only offers from *paired* peers, and arm a
    /// per-peer relay-receive fallback the first time a paired peer reaches out.
    private func ingest(blobs: [String], wan: PonyDirectWan) {
        // Sealed blobs first, so a 4.0 peer is marked before its plaintext duplicate is looked at.
        let sealedLines = blobs.filter { $0.hasPrefix(RelaySignaling.sealedLinePrefix) }
        let plainLines = blobs.filter { !$0.hasPrefix(RelaySignaling.sealedLinePrefix) }
        for line in sealedLines {
            guard let bytes = signaling.sealedPayload(line) else { continue }
            handleSealed(bytes, viaInbox: false, wan: wan)
        }
        for line in plainLines {
            guard let b = try? SignalBlob.decode(line), b.to == myHandle else { continue }
            guard isPinned(b.from) else { continue }   // trust gate: ignore unpaired senders
            guard !sealedPeers.contains(b.from) else { continue }   // downgrade: this peer seals
            accept(b, wan: wan)
        }
    }

    /// One sealed payload from the handle queue or this device's inbox: open it, then dispatch on
    /// its plaintext prefix (section 6.1).
    private func handleSealed(_ bytes: Data, viaInbox: Bool, wan: PonyDirectWan) {
        guard let identity = try? X25519Identity(ageIdentity: identitySecretKey) else { return }
        // 5.0: a sealed message may be to this device's hybrid key (PROTOCOL_v4.md section 4).
        var identities: [any AgeIdentity] = [identity]
        if let pq = pqIdentitySecret.flatMap({ try? PqIdentity(secretString: $0) }) { identities.append(pq.hybrid) }
        guard let plain = try? PairMessages.open(bytes, identities: identities) else { return }
        guard plain.hasPrefix(SealedSignal.prefix + "|") || plain.hasPrefix(SealedSignal.prefixV3 + "|") else {
            onInboxMessage?(plain)
            return
        }
        // parse() authenticates `from` with the signal MAC, so the trust gate checks a proven sender.
        // It also refuses an RPS2 from a pair that is post-quantum.
        guard let b = try? SealedSignal.parse(plain, myScalar: myScalar, myHandle: myHandle, pq: pq), isPinned(b.from) else { return }
        if !sealedPeers.contains(b.from) { sealedPeers.mark(b.from) }
        if let routing {
            if viaInbox {
                routing.markPeerUsesMyInbox(b.from)
            } else if !routing.peerUsesMyInbox(b.from), sendJobs[b.from] == nil, recvJobs[b.from] == nil {
                announceInbox(to: b.from)   // a 4.0 peer still reaching us by handle: tell it our inbox
            }
        }
        accept(b, wan: wan)
    }

    /// The relay `peer` polls: its route's relay when known, else this device's own.
    private func peerRelayBase(_ peer: String) -> URL? {
        routing?.routes.route(for: peer).map { RelayUrls.base($0.relay) }
    }

    /// Send this device's inbox announcement to `peer` (section 5.3), if the relay has mailboxes.
    private func announceInbox(to peer: String) {
        guard let routing, routing.cachedHasMailboxes, isPinned(peer), let sealed = routing.announcement(peer) else { return }
        signaling.sendRaw(sealed, toPeer: peer)
    }

    /// Post an already-sealed message (an unpair notice, say) to `peer`: to its inbox when a route
    /// is known, otherwise to its handle on this device's relay.
    public func sendSealed(_ sealed: Data, toPeer peer: String) {
        signaling.sendRaw(sealed, toPeer: peer)
    }

    /// Keep the inbox polled while the pair sheet is open.
    public func holdPolling(_ on: Bool) {
        held = on
        if on { startPolling() } else { stopPollingIfIdle() }
    }

    private func accept(_ b: SignalBlob, wan: PonyDirectWan) {
        // A receive is expected from this peer. If this is the first blob of a new
        // transfer (no live recv job), tear down any session left over from a previous
        // one so the incoming offer builds a fresh session, then arm the job.
        if sendJobs[b.from] == nil, recvJobs[b.from] == nil {
            // Only an offer starts an incoming transfer. An answer or candidate with no job
            // behind it is a straggler from a send that already finished; arming a receive for it
            // would leave a relay channel polling for a stream that never comes.
            guard b.kind == .offer else { return }
            wan.close(peer: b.from)
            ensureRecvJob(peer: b.from)
        }
        try? signaling.importSignal(b, into: wan)
    }

    private func ensureRecvJob(peer: String) {
        guard recvJobs[peer] == nil else { return }
        let rj = RecvJob()
        recvJobs[peer] = rj
        rj.fallback = Task { [weak self] in
            try? await Task.sleep(nanoseconds: self?.fallbackNanos ?? 12_000_000_000)
            guard let self, let job = self.recvJobs[peer], !job.finished, job.relay == nil else { return }
            self.armRelayReceive(peer: peer)
        }
    }

    private func armRelayReceive(peer: String) {
        guard let rj = recvJobs[peer], rj.relay == nil,
              let key = PonyPeerKeyProvider(myScalar: myScalar, myHandle: myHandle, pq: pq).pairKey(forPeer: peer) else { return }
        rj.usingRelay = true
        receiveStatus = String(localized: "Receiving via relay…")
        let ch = RelayStreamChannel(pairKey: key, selfHandle: myHandle, peerHandle: peer, peerRelayBase: peerRelayBase(peer))
        guard let spool = try? WanSpool(limits: receiveLimits()) else { return }
        ch.spool = spool
        ch.onFailed = { @Sendable [weak self] error in
            Task { @MainActor in
                spool.discard()
                self?.abortReceive(peer: peer, error: error)
            }
        }
        ch.onComplete = { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, let rj = self.recvJobs[peer], !rj.finished else { spool.discard(); return }
                rj.finished = true
                self.recvJobs[peer] = nil
                if let url = try? spool.finish() {
                    self.decodeAndFile(peer: peer, spoolURL: url)
                } else {
                    spool.discard()
                }
            }
        }
        rj.relay = ch
        ch.start()
    }

    private func stopPollingIfIdle() {
        guard !held, !receiveActive, sendJobs.isEmpty, recvJobs.isEmpty else { return }
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Delegate proxy

    private final class DelegateProxy: PonyDirectWanDelegate {
        var onState: (@Sendable (String, String) -> Void)?
        var onStreamBytes: (@Sendable (String, Data) -> Void)?
        var onStreamRecvDone: (@Sendable (String) -> Void)?
        var onStreamSendDone: (@Sendable (String, Bool) -> Void)?
        func wan(_ wan: PonyDirectWan, peer peerID: String, didChangeState state: PonyDirectWan.PathState) { onState?(peerID, state.rawValue) }
        func wan(_ wan: PonyDirectWan, peer peerID: String, didReceivePayload payload: Data) {}
        func wan(_ wan: PonyDirectWan, peer peerID: String, didReceiveStreamBytes bytes: Data) { onStreamBytes?(peerID, bytes) }
        func wanStreamReceiveDidComplete(_ wan: PonyDirectWan, peer peerID: String) { onStreamRecvDone?(peerID) }
        func wanStreamSendDidComplete(_ wan: PonyDirectWan, peer peerID: String, success: Bool) { onStreamSendDone?(peerID, success) }
    }
}

// MARK: - In-memory byte adapters

/// Serves a fixed Data to the session reader, returning empty Data at EOF.
private final class DataByteReader: ByteReader {
    private let data: Data
    private var pos = 0
    init(_ d: Data) { self.data = d }
    func read(maxLength: Int) throws -> Data {
        if pos >= data.count { return Data() }
        let end = min(pos + maxLength, data.count)
        defer { pos = end }
        return data.subdata(in: pos..<end)
    }
}

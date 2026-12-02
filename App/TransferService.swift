//
//  TransferService.swift
//  RelayPony
//
//  App coordinator for Phase 4b. Loads the device identity, drives the Bonjour listener (receive)
//  and browser (send), and runs transfers through RelayPonyKit's TransferRunner. All RelayPonyKit
//  calls take Sendable values and report back on the main actor, so this stays free of Network
//  framework and concurrency plumbing.
//
//  Phase 15: clip drops. Outgoing .txt files small enough to be drops get a real manifest mime
//  (text/plain or text/uri-list) instead of octet-stream, and a received single text/link drop
//  from a paired device can auto-copy to the clipboard behind a Settings toggle.
//
//  Phase 17: shared stores. The trust store lives in the App Group container (migrated from
//  Documents/trust.json on first run, original kept as backup) and the identity keychain item
//  carries the shared access group, both via SharedContainer — groundwork for the share
//  extension. Without the App Group capability both fall back to the original locations.
//

import SwiftUI
import Combine
import Network
import Photos
import UIKit
import RelayPonyKit
import AgePonyCore

/// Live progress of one transfer, in bytes, with a clamped fraction for a progress bar.
struct TransferProgress: Equatable {
    var done: Int64
    var total: Int64
    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

/// Rate-limits progress callbacks (which can fire once per 64 KB chunk) down to UI-friendly updates:
/// at most when the fraction moves about a percent, plus the final 100 percent. Lives off the main
/// actor since the callbacks arrive on a background queue.
final class ProgressThrottle: @unchecked Sendable {
    private var last = -1.0
    private let lock = NSLock()
    func shouldReport(done: Int64, total: Int64) -> Bool {
        let fraction = total > 0 ? Double(done) / Double(total) : 0
        lock.lock(); defer { lock.unlock() }
        if fraction >= 1.0 || fraction - last >= 0.01 {
            last = fraction
            return true
        }
        return false
    }
}

@MainActor
final class TransferService: ObservableObject {

    @Published var isListening = false
    @Published var listenStatus = String(localized: "Not listening", bundle: .language)
    @Published var receivedFiles: [TransferRunner.ReceivedFileInfo] = []

    @Published var discoveredPeers: [DiscoveredPeer] = []
    @Published var sendStatus = ""
    /// True only after a transfer completes successfully, for a language-independent success checkmark.
    @Published var lastSendOK = false
    /// Non-nil while a send is running, for the progress bar.
    @Published var sendProgress: TransferProgress?
    /// Non-nil while a receive is running, for the progress bar.
    @Published var receiveProgress: TransferProgress?
    /// Bumped when a send or receive finishes successfully, so views can fire a haptic and checkmark.
    @Published var sendTick = 0
    @Published var receiveTick = 0
    /// Transient status for the Files tab, e.g. the result of saving an image to Photos.
    @Published var filesStatus = ""

    // Pairing. trustRevision bumps whenever a pin changes so views recompute peer trust.
    @Published var pairStatus = ""
    @Published var trustRevision = 0
    /// The devices this device has pinned, newest-first, kept live for the Settings list.
    @Published var pairedDevices: [PinnedDevice] = []

    /// User-facing result of the last identity export/import (D5).
    @Published var identityBackupStatus = ""

    let ready: Bool
    let errorMessage: String?

    let handle: String
    private let secretKey: String
    private var listener: BonjourListener?
    private var browser: BonjourBrowser?
    private let trustStore: TrustStore
    private let myScalarData: Data
    /// 5.0: this device's post-quantum identity (PROTOCOL_v4.md section 2). Nil only if the
    /// identity failed to load.
    private let pqIdentity: PqIdentity?
    /// 5.0: each paired device's key exchange state, in the Keychain.
    private let pqPeerStore: PqPeerStore = SecretPqPeerStore(
        backing: KeychainIdentityStore(account: "pq-peers", accessGroup: SharedContainer.keychainAccessGroup))
    /// 5.0: the key exchange with paired devices (section 4). Built lazily, like `wan`.
    private(set) lazy var pqExchange: PqExchange? = makePqExchange()
    /// 5.0: each paired device's post-quantum state as the transfer paths see it (section 6).
    private let pqLink: PqLink

    /// Advanced: require post-quantum (plan D5). While on, this device neither sends to nor
    /// receives from a paired device whose pairing isn't post-quantum, and a paired device can't
    /// replace its post-quantum key without pairing again. Off by default.
    @Published var requirePq = UserDefaults.standard.bool(forKey: "requirePq") {
        didSet {
            UserDefaults.standard.set(requirePq, forKey: "requirePq")
            pqLink.requirePq = requirePq
        }
    }
    /// WAN-direct transfer engine for paired devices that aren't on the same LAN. Nil if the
    /// identity failed to load. Built lazily so its self-capturing closures are set up only
    /// after this object is fully initialized.
    private(set) lazy var wan: WanTransfer? = makeWan()

    /// 4.0 private inboxes and per-peer routes (PROTOCOL_v3.md section 5).
    let routing = InboxRouting()

    /// 4.0 mutual pairing (section 4). Nil if the identity failed to load. Built lazily, like `wan`.
    private(set) lazy var pairing: PairingService? = makePairing()

    /// The pair sheet and its prompts (PairSheet.swift).
    let pair = PairingModel()

    // MARK: 4.0 send flow state (plan sections 4.3, 4.4)

    /// Content picked or shared in, waiting to be sent.
    @Published var staged: [StagedFile] = []
    /// Whether the Send-to sheet is up.
    @Published var sendToOpen = false
    /// Devices to tick when the Send-to sheet opens (Send more).
    @Published var sendToPreselect: Set<String> = []
    /// The send the transfer screen shows, nil when there is none.
    @Published var batch: OutgoingBatch?
    /// Whether the transfer screen is in front (it can be put away while a send runs).
    @Published var transferVisible = false
    /// A one-line message for the banner: the outcome of something the user did, or an arrival.
    @Published var notice: String?

    /// The folder being zipped before the Send-to sheet opens (PROTOCOL_v3 section 12.1).
    @Published var folderPrep: String?
    /// The received zip being extracted, by file URL.
    @Published var extractingURL: URL?
    /// A just-extracted folder waiting for the user to pick where it goes in Files.
    @Published var extractedFolder: URL?
    var folderZips: Set<URL> = []
    var folderGeneration = 0
    /// Whether a Wi-Fi network is up, for the Home status.
    @Published private(set) var wifiAvailable = true

    // MARK: 4.0 paired-only receive state (PROTOCOL_v3 section 9)

    /// A device that tried to send here and was refused. Name and handle are its own claim.
    struct SendRequest: Identifiable, Equatable {
        let handle: String
        let name: String
        let at: Date
        var id: String { handle }
    }

    /// Recent refused senders, newest first, for the Requests section in Received.
    @Published var requests: [SendRequest] = []

    /// Advanced: take LAN transfers from devices that aren't paired. Off unless the user turns it on.
    /// Local network only (4.2). While on, this device makes no relay or STUN connection at all:
    /// no inbox polling, no relay feature check, no word codes, no internet sends, and pairing and
    /// unpairing notices travel over the LAN alone. Everything on the LAN works as usual. A
    /// transfer already running over the internet when it is turned on is left to finish.
    @Published var lanOnly = UserDefaults.standard.bool(forKey: "lanOnly") {
        didSet {
            guard lanOnly != oldValue else { return }
            UserDefaults.standard.set(lanOnly, forKey: "lanOnly")
            routing.lanOnly = lanOnly
            if lanOnly {
                wan?.holdPolling(false)
                wan?.stopReceiving()
            } else {
                if foreground { startWANReceive() }
                if pair.sheetOpen { wan?.holdPolling(true) }
            }
        }
    }

    @Published var acceptUnpaired = UserDefaults.standard.bool(forKey: "acceptUnpaired") {
        didSet {
            UserDefaults.standard.set(acceptUnpaired, forKey: "acceptUnpaired")
            gate.setAcceptUnpaired(acceptUnpaired)
        }
    }

    /// The listener's decision, readable from its background queue.
    private lazy var gate = ReceiveGate(myScalar: myScalarData, myHandle: handle, pq: pqLink)

    var batchSpecs: [TransferRunner.OutgoingFileSpec] = []
    private var batchAccessed: [URL] = []
    private var lanCancellers: [String: SendCanceller] = [:]
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var wanCancellable: AnyCancellable?
    private var wanAccessed: [String: [URL]] = [:]

    init() {
        // Trust store in the shared App Group container, so the share extension reads the same
        // pinned devices. The original Documents/trust.json is migrated on first sight (copied,
        // kept as backup). Without the App Group capability this resolves to the Documents URL
        // and behaves exactly as before; fall back to in-memory only if the file can't open.
        let legacyTrustURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("trust.json")
        let trustURL = SharedContainer.migrateIfNeeded(
            legacy: legacyTrustURL,
            shared: SharedContainer.trustStoreURL()
        )
        if let fileStore = try? FileTrustStore(fileURL: trustURL) {
            trustStore = fileStore
        } else {
            trustStore = InMemoryTrustStore()
        }

        do {
            let store = KeychainIdentityStore(accessGroup: SharedContainer.keychainAccessGroup)
            let loaded = try DeviceIdentity.loadOrCreate(store: store)
            handle = loaded.recipientHandle
            secretKey = loaded.identity.ageIdentityString
            myScalarData = loaded.privateScalar
            // If this ever fails the app still works, on the 4.x forms only.
            let pq = try? DeviceIdentity.loadOrCreatePq(store: Self.pqIdentityStore())
            pqIdentity = pq
            if let pq {
                pqLink = PqLink(myScalar: loaded.privateScalar, myHandle: loaded.recipientHandle,
                                myPqPublicKey: pq.publicKey, store: pqPeerStore)
            } else {
                pqLink = .none
            }
            ready = true
            errorMessage = nil
        } catch {
            handle = ""
            secretKey = ""
            myScalarData = Data()
            pqIdentity = nil
            pqLink = .none
            ready = false
            errorMessage = "Identity load failed: \(error.localizedDescription)"
        }

        routing.lanOnly = lanOnly
        pqLink.requirePq = requirePq
        refreshPaired()
        wirePairing()
        gate.setAcceptUnpaired(acceptUnpaired)
        gate.onRefused = { [weak self] handle, name in
            Task { @MainActor in self?.noteRequest(handle: handle, name: name) }
        }

        wifiMonitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.wifiAvailable = up }
        }
        wifiMonitor.start(queue: DispatchQueue(label: "relaypony.wifi"))

        // Pairs made before 5.0, and any exchange a lost message left unfinished.
        Task { @MainActor [weak self] in self?.startPqExchanges() }
    }

    // MARK: - 5.0 post-quantum key exchange (PROTOCOL_v4.md section 4)

    /// Where the hybrid identity lives: its own Keychain item, so the X25519 one is untouched.
    private static func pqIdentityStore() -> KeychainIdentityStore {
        KeychainIdentityStore(account: "device-pq-identity", accessGroup: SharedContainer.keychainAccessGroup)
    }

    /// The fingerprint of this device's post-quantum key, bound to its handle. Shown in Settings.
    var pqFingerprint: String {
        pqIdentity.map { PqPair.pqId(handle: handle, pqPublicKey: $0.publicKey) } ?? ""
    }

    /// Whether the pairing with `handle` is post-quantum yet (shown in the paired devices list).
    func isPostQuantum(_ handle: String) -> Bool { pqExchange?.isReady(handle) ?? false }

    private func makePqExchange() -> PqExchange? {
        guard ready, let pqIdentity else { return nil }
        let exchange = PqExchange(
            myScalar: myScalarData, myHandle: handle, pqIdentity: pqIdentity, trust: trustStore, store: pqPeerStore,
            send: { [weak self] peer, payload in self?.sendPqMessage(peer: peer, payload: payload) }
        )
        exchange.allowKeyChange = { [weak self] in !(self?.requirePq ?? false) }
        exchange.onEvent = { [weak self] event in
            guard let self else { return }
            self.trustRevision += 1
            self.refreshPaired()
            switch event {
            case .keyChanged(let h):
                self.notice = String(localized: "\(self.pinnedName(h)) has a new post-quantum key. The pairing was updated.", bundle: .language)
            case .keyChangeRefused(let h):
                self.notice = String(localized: "\(self.pinnedName(h)) sent a new post-quantum key. Pair the two again to accept it.", bundle: .language)
            case .ready:
                break
            }
        }
        return exchange
    }

    private func pinnedName(_ handle: String) -> String {
        trustStore.get(handle)?.name ?? String(handle.prefix(12))
    }

    /// What a LAN send to one device is encrypted to and tagged with (PROTOCOL_v4.md section 6).
    private struct LanSendKeys {
        /// The peer's hybrid key when the pair is post-quantum, nil for a 4.x device.
        let peerPq: Data?
        let helloAuth: @Sendable (Data) -> Data
    }

    /// The keys for a LAN send to `peer`, or the message to show when it must not go out. A
    /// post-quantum pair gets the hybrid key and an RPH2 tag. A 4.x device gets the handle and RPH1,
    /// unless the user requires post-quantum. A device that has sent a hybrid key but whose
    /// exchange isn't finished is never sent to on the 4.x forms.
    private func lanSendKeys(for peer: String) -> Result<LanSendKeys, PqBlocked> {
        switch pqLink.mode(peer) {
        case .ready:
            guard let peerPq = pqLink.peerPq(peer), let k5 = pqLink.k5(peer, info: PqPair.helloInfo) else {
                return .failure(PqBlocked(pending: true))
            }
            return .success(LanSendKeys(peerPq: peerPq, helloAuth: HelloAuth.signerV2(k5Hello: k5)))
        case .pending:
            return .failure(PqBlocked(pending: true))
        case .classic:
            if requirePq { return .failure(PqBlocked(pending: false)) }
            return .success(LanSendKeys(peerPq: nil, helloAuth: HelloAuth.signer(myScalar: myScalarData, myHandle: handle, peerHandle: peer)))
        }
    }

    private struct PqBlocked: Error { let pending: Bool }

    private func pqBlockedMessage(_ peer: String, pending: Bool) -> String {
        pending
            ? String(localized: "Still setting up post-quantum keys with \(pinnedName(peer)). Try again in a moment.", bundle: .language)
            : String(localized: "\(pinnedName(peer)) isn't on RelayPony 5 yet, and this device requires post-quantum.", bundle: .language)
    }

    /// Give a just-started key exchange with `peer` a moment before sending to it: up to
    /// `seconds`, returning as soon as the pair is post-quantum. A 4.x device never answers, so this
    /// simply runs out.
    private func waitForPq(_ peer: String, seconds: Double) async {
        if pairing != nil { pqExchange?.start(peer, force: true) }
        let steps = Int(seconds / 0.15)
        for _ in 0..<steps {
            if pqLink.mode(peer) == .ready { return }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    /// A key message goes to the peer's inbox on its relay when there is a route and relays are
    /// allowed, and over the LAN when the peer is in sight. No waiting for discovery: this runs often.
    private func sendPqMessage(peer: String, payload: Data) {
        if !lanOnly, let r = routing.routes.route(for: peer) {
            let client = routing.client(for: r.relay)
            Task { try? await client.mboxSend(r.inboxId, payload: payload) }
        }
        deliverPairOverLan(peer: peer, payload: payload, retries: 0)
    }

    /// Nudge the exchange with every paired device that isn't post-quantum yet. Throttled per peer.
    private func startPqExchanges() {
        guard pairing != nil, let pqExchange else { return }      // the pairing service handles the replies
        for device in trustStore.all() { pqExchange.start(device.recipientHandle) }
    }

    /// A paired device in sight that isn't post-quantum yet: offer it our hybrid key over the LAN.
    /// A 4.x device drops the message; the exchange throttles itself to once a minute per peer.
    private func nudgePqForDiscovered() {
        guard pairing != nil, let pqExchange else { return }
        for peer in discoveredPeers where peer.pairCapable && isPinned(peer.recipientHandle) {
            pqExchange.start(peer.recipientHandle)
        }
    }

    /// Connect the pair sheet's model to the pairing service and the rest of the app.
    private func wirePairing() {
        pair.myHandle = handle
        pair.service = { [weak self] in self?.pairing }
        pair.setListening = { [weak self] on in self?.setPairSheetOpen(on) }
        pair.onPinned = { [weak self] handle, _ in
            guard let self else { return }
            self.requests.removeAll { $0.handle == handle }
            self.trustRevision += 1
            self.refreshPaired()
        }
        pair.pinWordCodePeer = { [weak self] peer in
            guard let self else { return }
            try? self.trustStore.pin(handle: peer.handle, name: peer.name, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
            self.routing.routes.put(PeerRoute(inboxId: peer.inboxId, relay: peer.relay), for: peer.handle)
            if self.pairing != nil { self.pqExchange?.start(peer.handle, force: true) }
        }
        pair.isLanOnly = { [weak self] in self?.lanOnly ?? false }
        pair.makeWordCode = { [weak self] in
            // Word codes go through the relay, so there are none in local network only.
            guard let self, self.ready, !self.lanOnly else { return nil }
            return self.wordCode()
        }
        pair.onPairAndSend = { [weak self] peer in
            // The key exchange with a device paired a moment ago has only just started. Give it a
            // few seconds, so the first send to a 5.0 device is already post-quantum.
            Task { @MainActor [weak self] in
                await self?.waitForPq(peer, seconds: 3)
                self?.sendToDevices([peer])
            }
        }
    }

    /// Build the WAN engine and wire its callbacks. Called lazily, after init, so capturing
    /// `self` in its closures is safe.
    private func makeWan() -> WanTransfer? {
        guard ready else { return nil }
        let engine = WanTransfer(
            myScalar: myScalarData,
            myHandle: handle,
            identitySecretKey: secretKey,
            deviceName: deviceName,
            saveDirectory: { [weak self] in
                self?.inboxDirectory
                    ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            },
            isPinned: { [weak self] h in self?.isPinned(h) ?? false },
            routing: routing,
            pq: pqLink
        )
        engine.onPqBlocked = { [weak self] peer, mode in
            guard let self else { return }
            self.updateLeg(peer) { $0.error = self.pqBlockedMessage(peer, pending: mode == .pending) }
            // The exchange with this device is unfinished: push it along, by relay and LAN.
            if mode == .pending, self.pairing != nil { self.pqExchange?.start(peer, force: true) }
        }
        let scalar = myScalarData, me = handle, pqLink = self.pqLink
        routing.announcement = { [weak routing] peer in
            guard let routing else { return nil }
            let a = PairMessages.InboxAnnouncement(from: me, to: peer, inboxId: routing.myInboxId, relay: routing.myRelay())
            guard let plain = try? PairMessages.encodeInbox(a, myScalar: scalar) else { return nil }
            // 5.0: to the peer's hybrid key once it has one.
            return pqLink.sealToHybrid(peer, plain: plain) ?? (try? PairMessages.seal(toHandle: peer, plain: plain))
        }
        engine.pqIdentitySecret = pqIdentity?.secretString
        engine.onInboxMessage = { [weak self] plain in _ = self?.pairing?.onSealedPlain(plain) }
        engine.onReceived = { [weak self] batch in self?.recordWanReceived(batch) }
        engine.onSendFinished = { [weak self] peer, success in
            guard let self else { return }
            for url in self.wanAccessed[peer] ?? [] { url.stopAccessingSecurityScopedResource() }
            self.wanAccessed[peer] = nil
            if success { self.sendTick += 1 }
        }
        engine.onSendPhase = { [weak self] peer, phase in self?.onWanPhase(peer: peer, phase: phase) }
        engine.onSendProgress = { [weak self] peer, fraction in
            self?.updateLeg(peer) { leg in
                if leg.route != .nearby && leg.active { leg.progress = fraction }
            }
        }
        // Re-publish the engine's state so views observing this service update on WAN changes.
        wanCancellable = engine.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        return engine
    }

    /// Build the pairing service. Its mailer delivers by both paths: the relay mailbox in the
    /// background, and a LAN PAIR frame when the peer is discovered with `pr=1`.
    private func makePairing() -> PairingService? {
        guard ready, let identity = try? X25519Identity(ageIdentity: secretKey) else { return nil }
        let routing = self.routing
        let service = PairingService(
            identity: identity,
            myName: { [weak self] in self?.deviceName ?? "" },
            myInbox: { routing.myInboxId },
            myRelay: { routing.myRelay() },
            trust: trustStore,
            routes: routing.routes,
            mailer: { [weak self] peer, relay, inbox, payload in
                // Local network only: the LAN copy alone.
                if !routing.lanOnly {
                    let client = routing.client(for: relay)
                    Task { try? await client.mboxSend(inbox, payload: payload) }
                }
                Task { @MainActor in self?.deliverPairOverLan(peer: peer, payload: payload) }
            }
        )
        service.pq = pqExchange
        service.pqIdentity = pqIdentity
        service.pqLink = pqLink
        service.onEvent = { [weak self] ev in
            guard let self else { return }
            switch ev {
            case .paired, .pairedOneWay: self.trustRevision += 1; self.refreshPaired()
            case .unpaired(let handle, _): self.afterUnpin(handle)
            default: break
            }
            self.pair.onEvent(ev)
        }
        return service
    }

    /// Whether opening the pair sheet started the listener or the browser, to undo on close.
    private var pairStartedListening = false
    private var pairStartedBrowsing = false

    /// The pair sheet opened or closed. While it is up the inbox is polled, and the LAN listener and
    /// browser run even if the user isn't on Receive or Send, so the PAIR_REQ and PAIR_ACK can travel
    /// over Wi-Fi with no internet. Closing the sheet puts both back the way it found them.
    func setPairSheetOpen(_ open: Bool) {
        wan?.holdPolling(open && !lanOnly)
        if open {
            if !isListening { startListening(); pairStartedListening = isListening }
            if browser == nil { startBrowsing(); pairStartedBrowsing = true }
        } else {
            if pairStartedListening { stopListening(); pairStartedListening = false }
            if pairStartedBrowsing { stopBrowsing(); pairStartedBrowsing = false }
        }
    }

    /// Send a sealed pairing message straight to `peer` over the LAN when it is discovered and
    /// advertises `pr=1` (PROTOCOL_v3 section 4.5). If it hasn't shown up yet (the QR was scanned a
    /// moment after the sheet opened), look again shortly. Best effort: the relay copy goes out
    /// regardless.
    private func deliverPairOverLan(peer: String, payload: Data, retries: Int = 3) {
        if let target = discoveredPeers.first(where: { $0.recipientHandle == peer && $0.pairCapable }) {
            let endpoint = target.endpoint
            DispatchQueue.global(qos: .userInitiated).async {
                try? LanPair.send(to: endpoint, sealed: payload)
            }
            return
        }
        guard retries > 0, browser != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.deliverPairOverLan(peer: peer, payload: payload, retries: retries - 1)
        }
    }

    // MARK: - Word-code pairing (PROTOCOL_v3.md section 7)

    /// A word-code pairing for this device (driven by PairingModel).
    func wordCode() -> WordCodePairing {
        let routing = self.routing
        let me = PakeDetails(handle: handle, name: deviceName, inboxId: routing.myInboxId, relay: routing.myRelay())
        return WordCodePairing(me: me, mailboxesFor: { relay in routing.client(for: relay) })
    }

    // MARK: - Pairing

    /// The pairing payload to show as a QR code: this device's identity for the other side to pin.
    var myQrString: String? {
        guard ready else { return nil }
        let payload = QrPayload(
            version: QrPayload.currentVersion,
            schemeId: Session.schemeAge,
            recipientHandle: handle,
            deviceName: deviceName
        )
        return try? payload.encode()
    }

    var myDeviceName: String { deviceName }

    func isPinned(_ peerHandle: String) -> Bool {
        Pairing.canSendOneTap(advertisedHandle: peerHandle, store: trustStore)
    }

    /// SAS to read aloud as the no-camera fallback: derived from both handles, order-independent.
    func sasCode(for peerHandle: String) -> String {
        Sas.code(handle, peerHandle)
    }

    /// Pin a peer from a scanned QR string. Returns true on success.
    @discardableResult
    func pinScanned(_ text: String) -> Bool {
        do {
            let payload = try QrPayload.decode(text)
            try Pairing.pinScanned(payload, store: trustStore)
            trustRevision += 1
            refreshPaired()
            pairStatus = String(localized: "Paired with \(payload.deviceName)", bundle: .language)
            return true
        } catch {
            pairStatus = String(localized: "That QR code is not a RelayPony pairing code.", bundle: .language)
            return false
        }
    }

    /// A scanned peer held for verification before it is trusted. The SAS is shown on both devices so
    /// the user can confirm the same six digits appear on each, defeating a man-in-the-middle swap.
    struct ScannedPeer: Identifiable, Equatable {
        let handle: String
        let name: String
        let sas: String
        var id: String { handle }
    }

    /// Decode a scanned QR and compute its SAS, without trusting it yet. Returns nil if the code is
    /// not a RelayPony pairing code.
    func stageScanned(_ text: String) -> ScannedPeer? {
        guard let payload = try? QrPayload.decode(text) else {
            pairStatus = String(localized: "That QR code is not a RelayPony pairing code.", bundle: .language)
            return nil
        }
        pairStatus = ""
        return ScannedPeer(
            handle: payload.recipientHandle,
            name: payload.deviceName,
            sas: Sas.code(handle, payload.recipientHandle)
        )
    }

    /// Trust a peer the user has verified by SAS. Pins it and refreshes the paired list.
    func confirmPairing(_ peer: ScannedPeer) {
        do {
            try Pairing.pin(recipientHandle: peer.handle, name: peer.name, store: trustStore)
            trustRevision += 1
            refreshPaired()
            pairStatus = String(localized: "Paired with \(peer.name)", bundle: .language)
        } catch {
            pairStatus = String(localized: "Could not save the pairing. Try again.", bundle: .language)
        }
    }

    /// Unpair a device (PROTOCOL_v3.md section 4.7). The notice goes out best effort by every path:
    /// the peer's inbox, its handle queue on this device's relay, and the LAN when it is discovered.
    /// Then the pin and route are dropped here.
    func unpair(_ device: PinnedDevice) {
        let handle = device.recipientHandle
        if let pairing, let notice = try? pairing.unpairNotice(for: handle) {
            if !lanOnly, let r = routing.routes.route(for: handle) {
                let client = routing.client(for: r.relay)
                Task { try? await client.mboxSend(r.inboxId, payload: notice) }
            }
            pairing.forget(handle)
            // The route is gone now, so this one goes to the handle queue.
            if !lanOnly { wan?.sendSealed(notice, toPeer: handle) }
            deliverPairOverLan(peer: handle, payload: notice)
        } else {
            try? trustStore.remove(handle)
            routing.routes.remove(handle)
        }
        afterUnpin(handle)
    }

    /// The name a paired device gave for itself, which a nickname set here may be hiding.
    func givenName(_ handle: String) -> String {
        (trustStore as? FileTrustStore)?.givenName(handle) ?? trustStore.get(handle)?.name ?? ""
    }

    /// Give a paired device a name that only this device uses; blank goes back to the name the
    /// device gave. Trust stays keyed on the handle, so a nickname changes labels and nothing else.
    func renameDevice(_ device: PinnedDevice, to nickname: String) {
        guard let store = trustStore as? FileTrustStore else { return }
        try? store.rename(device.recipientHandle, nickname: nickname)
        trustRevision += 1
        refreshPaired()
    }

    /// Clean-up shared by unpairing here and being unpaired by the other device.
    private func afterUnpin(_ handle: String) {
        routing.forgetPeerUsesMyInbox(handle)
        trustRevision += 1
        refreshPaired()
    }

    /// Build a passphrase-protected backup of this device's identity + paired devices (D5). Returns
    /// the `.age` bytes, or nil if the identity isn't ready.
    func makeBackup(passphrase: String) -> Data? {
        guard ready else { return nil }
        return try? IdentityBackup.export(passphrase: passphrase, identitySecret: secretKey, devices: trustStore.all(),
                                          inboxId: routing.myInboxId, routes: routing.routes.all(),
                                          pqIdentitySecret: pqIdentity?.secretString,
                                          pqPeers: pqPeerStore.all().mapValues { $0.encode() })
    }

    /// Import a backup: persist its keypair (takes effect next launch) and merge its paired devices
    /// into the trust store now. Reports the outcome in `identityBackupStatus`.
    func importIdentity(passphrase: String, data: Data) {
        do {
            let imported = try IdentityBackup.importBackup(passphrase: passphrase, data: data)
            let store = KeychainIdentityStore(accessGroup: SharedContainer.keychainAccessGroup)
            try store.saveSecret(imported.identitySecret)
            for device in imported.devices {
                try? trustStore.pin(handle: device.recipientHandle, name: device.name, nowMs: device.pinnedAtEpochMs)
            }
            for (h, r) in imported.routes { routing.routes.put(r, for: h) }
            if let inbox = imported.inboxId { routing.setInboxId(inbox) }
            // A format 1 backup has no post-quantum identity: this device keeps its own. Pair
            // secrets only make sense with the hybrid key they were made for.
            if let pqSecret = imported.pqIdentitySecret {
                try Self.pqIdentityStore().saveSecret(pqSecret)
                for (h, line) in imported.pqPeers {
                    if let peer = PqPeer.decode(line) { pqPeerStore.put(peer, for: h) }
                }
            }
            trustRevision += 1
            refreshPaired()
            identityBackupStatus = String(localized: "Imported \(imported.devices.count) device(s). Restart RelayPony to switch to the imported identity.", bundle: .language)
        } catch IdentityBackup.BackupError.wrongPassphrase {
            identityBackupStatus = String(localized: "Wrong passphrase, or not a RelayPony backup.", bundle: .language)
        } catch {
            identityBackupStatus = String(localized: "Import failed: \(error.localizedDescription)", bundle: .language)
        }
    }

    /// Export ONLY the address book (paired devices), passphrase-protected. No identity secret.
    func makeAddressBackup(passphrase: String) -> Data? {
        try? IdentityBackup.exportAddresses(passphrase: passphrase, devices: trustStore.all())
    }

    /// Import an address backup: merge its devices into the trust store. Never touches the identity.
    func importAddresses(passphrase: String, data: Data) {
        do {
            let devices = try IdentityBackup.importAddresses(passphrase: passphrase, data: data)
            for d in devices {
                try? trustStore.pin(handle: d.recipientHandle, name: d.name, nowMs: d.pinnedAtEpochMs)
            }
            trustRevision += 1
            refreshPaired()
            identityBackupStatus = String(localized: "Imported \(devices.count) address(es).", bundle: .language)
        } catch IdentityBackup.BackupError.wrongPassphrase {
            identityBackupStatus = String(localized: "Wrong passphrase, or not a RelayPony backup.", bundle: .language)
        } catch {
            identityBackupStatus = String(localized: "Import failed: \(error.localizedDescription)", bundle: .language)
        }
    }

    /// Stage a device discovered over Bonjour for SAS verification. Both devices already know each
    /// other's handle from discovery, so the same six digits appear on each side.
    func stageDiscovered(_ peer: DiscoveredPeer) -> ScannedPeer {
        ScannedPeer(handle: peer.recipientHandle, name: peer.name, sas: Sas.code(handle, peer.recipientHandle))
    }

    /// Delete a received file from disk and drop it from the list.
    func deleteReceived(_ file: TransferRunner.ReceivedFileInfo) {
        try? FileManager.default.removeItem(at: file.url)
        receivedFiles.removeAll { $0.url == file.url }
    }

    /// Save a received image into the photo library. Uses add-only access so it only ever adds, never
    /// reads the user's existing photos. Reports the outcome in filesStatus.
    func saveToPhotos(_ file: TransferRunner.ReceivedFileInfo) {
        let url = file.url
        let name = file.name
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { authStatus in
            guard authStatus == .authorized || authStatus == .limited else {
                Task { @MainActor in
                    self.filesStatus = String(localized: "Allow photo access in Settings to save images.", bundle: .language)
                }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
            } completionHandler: { success, error in
                Task { @MainActor in
                    if success {
                        self.filesStatus = String(localized: "Saved \(name) to Photos", bundle: .language)
                        Haptics.success()
                    } else {
                        self.filesStatus = String(localized: "Could not save: \(error?.localizedDescription ?? "unknown error")", bundle: .language)
                    }
                }
            }
        }
    }

    private func refreshPaired() {
        pairedDevices = trustStore.all().reversed()
        gate.update(pinned: pairedDevices)
    }

    private func noteRequest(handle: String, name: String) {
        requests.removeAll { $0.handle == handle }
        requests.insert(SendRequest(handle: handle, name: name, at: Date()), at: 0)
        if requests.count > 10 { requests.removeLast(requests.count - 10) }
    }

    func dismissRequest(_ request: SendRequest) {
        requests.removeAll { $0.id == request.id }
    }

    /// The label for received files: the name this device paired with, never the sender's own.
    private func senderLabel(handle: String, claimedName: String) -> String {
        gate.pinnedName(handle) ?? String(localized: "\(claimedName) (not paired)", bundle: .language)
    }

    private var deviceName: String {
        let stored = FileTrustStore.cleanName(UserDefaults.standard.string(forKey: "deviceName") ?? "")
        if !stored.isEmpty { return stored }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    private var inboxDirectory: URL {
        // Write directly into Documents. Creating a subdirectory is being denied on device, and
        // Documents always exists and is writable, so there is no directory to create.
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Receive

    func startListening() {
        guard ready, !isListening else { return }
        let secret = secretKey
        let dir = inboxDirectory
        let myName = deviceName
        let myHandle = handle
        let gate = self.gate
        let pqSecret = pqIdentity?.secretString
        // pairCapable: inbound connections go through receiveOrPair, which accepts a PAIR frame.
        let listener = BonjourListener(deviceName: deviceName, recipientHandle: handle, pairCapable: true)
        listener.start(
            onConnection: { connection in
                let throttle = ProgressThrottle()
                TransferRunner.receiveOrPair(
                    on: connection,
                    identitySecretKey: secret,
                    pqIdentitySecret: pqSecret,
                    saveDirectory: dir,
                    deviceName: myName,
                    recipientHandle: myHandle,
                    gate: { hello in gate.decide(hello) },
                    onProgress: { done, total in
                        guard throttle.shouldReport(done: done, total: total) else { return }
                        Task { @MainActor in self.receiveProgress = TransferProgress(done: done, total: total) }
                    },
                    onPair: { sealed in
                        Task { @MainActor in self.pairing?.onLanPair(sealed) }
                    }
                ) { result in
                    switch result {
                    case .success(nil):
                        break   // a PAIR frame, or a connection that left without sending anything
                    case .success(let summary?):
                        let files = summary.files
                        let senderHandle = summary.senderHandle
                        let claimed = summary.senderName
                        Task { @MainActor in
                            let sender = self.senderLabel(handle: senderHandle, claimedName: claimed)
                            self.receiveProgress = nil
                            self.receivedFiles.append(contentsOf: files)
                            self.listenStatus = String(format: NSLocalizedString("status.received", comment: ""), files.count, sender)
                            self.notice = self.listenStatus
                            self.receiveTick += 1
                            self.autoCopyIfClipDrop(files: files, senderHandle: senderHandle)
                            self.autoSaveImagesIfEnabled(files: files, senderHandle: senderHandle)
                        }
                    case .failure(let error):
                        // Refused at HELLO (section 9.2): nothing was written, and the sender is
                        // listed under Requests by the gate. Not a failed transfer.
                        if error is RefusedError {
                            Task { @MainActor in self.receiveProgress = nil }
                            return
                        }
                        let message = String(localized: "Receive failed: \(error.localizedDescription)", bundle: .language)
                        Task { @MainActor in
                            self.receiveProgress = nil
                            self.listenStatus = message
                        }
                    }
                }
            },
            onError: { error in
                let message = String(localized: "Listener error: \(error.localizedDescription)", bundle: .language)
                Task { @MainActor in
                    self.listenStatus = message
                    self.isListening = false
                }
            }
        )
        self.listener = listener
        isListening = true
        listenStatus = String(localized: "Listening as \(deviceName)", bundle: .language)
    }

    func stopListening() {
        listener?.stop()
        listener = nil
        isListening = false
        listenStatus = String(localized: "Not listening", bundle: .language)
    }

    /// Phase 20 (A6): when the toggle is on, silently add any received images from a paired
    /// sender to the photo library, using add-only access requested once for the whole batch.
    private func autoSaveImagesIfEnabled(files: [TransferRunner.ReceivedFileInfo], senderHandle: String) {
        guard UserDefaults.standard.bool(forKey: "autoSavePhotos"), isPinned(senderHandle) else { return }
        let images = files.filter { Self.isImageName($0.name) }
        guard !images.isEmpty else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                for image in images {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: image.url, options: nil)
                }
            } completionHandler: { success, _ in
                Task { @MainActor in
                    if success {
                        self.filesStatus = String(localized: "Saved images to Photos", bundle: .language)
                        Haptics.success()
                    }
                }
            }
        }
    }

    /// Shared image-extension check (used by auto-save and the Files thumbnails).
    static func isImageName(_ name: String) -> Bool {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "bmp": return true
        default: return false
        }
    }

    /// Phase 15: when the toggle is on and a paired device sent exactly one small text or link
    /// drop, put it straight on the clipboard. Batches never auto-copy (a stray .txt in a batch
    /// must not clobber the clipboard), and neither does anything from an unpaired sender.
    private func autoCopyIfClipDrop(files: [TransferRunner.ReceivedFileInfo], senderHandle: String) {
        guard UserDefaults.standard.bool(forKey: "autoCopyTextDrops"),
              isPinned(senderHandle),
              files.count == 1,
              let file = files.first,
              file.url.pathExtension.lowercased() == "txt",
              file.size <= Int64(ClipDrop.maxSniffBytes),
              let data = try? Data(contentsOf: file.url) else { return }
        switch ClipDrop.sniff(data) {
        case .url(let link):
            UIPasteboard.general.string = link
        case .text:
            UIPasteboard.general.string = String(decoding: data, as: UTF8.self)
        case .none:
            return
        }
        filesStatus = String(localized: "Copied to clipboard", bundle: .language)
    }

    // MARK: - Send

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = BonjourBrowser()
        browser.start(onPeers: { peers in
            // Bonjour reports this device's own advertisement too; it is never a peer (#6).
            Task { @MainActor in
                self.discoveredPeers = peers.filter { $0.recipientHandle != self.handle }
                self.nudgePqForDiscovered()
            }
        })
        self.browser = browser
    }

    // MARK: - WAN transfer (paired, not on the same LAN)

    /// Begin accepting incoming WAN transfers from paired peers (call when the Receive tab is
    /// visible). Only paired senders are accepted.
    func startWANReceive() {
        guard !lanOnly else { return }
        wan?.startReceiving()
    }

    /// Stop accepting incoming WAN transfers. In-flight receives finish.
    func stopWANReceive() { wan?.stopReceiving() }

    /// Send staged files to a paired device over the internet (direct hole-punch, relay fallback).
    func sendWAN(fileURLs urls: [URL], to device: PinnedDevice) {
        guard !lanOnly else {
            sendStatus = String(localized: "\(device.name) isn't on this network, and Local network only is on.", bundle: .language)
            return
        }
        guard let wan else {
            sendStatus = String(localized: "WAN is unavailable on this device.", bundle: .language)
            return
        }
        guard !urls.isEmpty else {
            sendStatus = String(localized: "Add files to send first.", bundle: .language)
            return
        }
        var accessed: [URL] = []
        var specs: [TransferRunner.OutgoingFileSpec] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() { accessed.append(url) }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            specs.append(.init(url: url, name: url.lastPathComponent, mime: manifestMime(for: url, size: size), size: size))
        }
        wanAccessed[device.recipientHandle] = accessed
        wan.sendWAN(files: specs, toPeerHandle: device.recipientHandle, senderName: deviceName, senderHandle: handle)
    }

    /// File a completed WAN receive into the inbox, mirroring the LAN receive completion.
    private func recordWanReceived(_ batch: WanTransfer.ReceivedBatch) {
        receivedFiles.append(contentsOf: batch.files)
        let label = gate.pinnedName(batch.peerHandle) ?? batch.senderName
        listenStatus = String(format: NSLocalizedString("status.received", comment: ""), batch.files.count, label)
        notice = listenStatus
        receiveTick += 1
        autoCopyIfClipDrop(files: batch.files, senderHandle: batch.senderHandle)
        autoSaveImagesIfEnabled(files: batch.files, senderHandle: batch.senderHandle)
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
        discoveredPeers = []
    }

    func send(fileURL: URL, to peer: DiscoveredPeer) {
        send(fileURLs: [fileURL], to: peer)
    }

    func send(fileURLs urls: [URL], to peer: DiscoveredPeer) {
        guard ready else { return }
        guard isPinned(peer.recipientHandle) else {
            sendStatus = String(localized: "Pair with \(peer.name) first, then send.", bundle: .language)
            return
        }
        guard !urls.isEmpty else {
            sendStatus = String(localized: "Add files to send first.", bundle: .language)
            return
        }

        // Hold the security-scoped resource open for each file for the whole transfer; the runner
        // streams them from disk. Access is released for all of them in the completion.
        var accessed: [URL] = []
        var specs: [TransferRunner.OutgoingFileSpec] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() { accessed.append(url) }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            specs.append(.init(url: url, name: url.lastPathComponent, mime: manifestMime(for: url, size: size), size: size))
        }

        lastSendOK = false
        let label = urls.count == 1 ? (urls.first?.lastPathComponent ?? "1 file") : "\(urls.count) files"
        let myName = deviceName
        let myHandle = handle
        let total = specs.reduce(Int64(0)) { $0 + $1.size }
        sendStatus = String(format: NSLocalizedString("status.sending_to", comment: ""), label, peer.name)
        sendProgress = TransferProgress(done: 0, total: total)

        let throttle = ProgressThrottle()
        TransferRunner.send(
            to: peer.endpoint,
            peerRecipientHandle: peer.recipientHandle,
            senderDeviceName: myName,
            senderRecipientHandle: myHandle,
            files: specs,
            peerMaxWire: peer.maxWire,
            onProgress: { done, total in
                guard throttle.shouldReport(done: done, total: total) else { return }
                Task { @MainActor in self.sendProgress = TransferProgress(done: done, total: total) }
            }
        ) { result in
            for url in accessed { url.stopAccessingSecurityScopedResource() }
            Task { @MainActor in
                self.sendProgress = nil
                switch result {
                case .success:
                    self.sendStatus = String(format: NSLocalizedString("status.sent_to", comment: ""), label, peer.name)
                    self.lastSendOK = true
                    self.sendTick += 1
                case .failure(let error):
                    self.sendStatus = String(localized: "Send failed: \(error.localizedDescription)", bundle: .language)
                }
            }
        }
    }

    // MARK: - 4.0: always ready while open (plan section 9.1)

    private var foreground = false

    /// The app came to the front (true) or went to the background (false). While it is in front
    /// this device listens on the LAN, polls its relay inbox and browses for nearby devices, so
    /// there is no Receive tab to remember.
    func setForeground(_ front: Bool) {
        guard front != foreground else { return }
        foreground = front
        if front {
            startListening()
            startWANReceive()
            startBrowsing()
        } else {
            stopListening()
            stopWANReceive()
            stopBrowsing()
        }
    }

    // MARK: - 4.0 send flow (plan sections 4.3, 4.4, 8.1)

    /// Stage picked or shared files and open the Send-to sheet, once the picker has gone away.
    func stage(urls: [URL]) {
        var files: [StagedFile] = []
        for url in urls {
            let started = url.startAccessingSecurityScopedResource()
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            if started { url.stopAccessingSecurityScopedResource() }
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            files.append(StagedFile(url: url, name: url.lastPathComponent, size: size))
        }
        guard !files.isEmpty else { return }
        staged = files
        sweepFolderZips()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self, !self.staged.isEmpty, self.batch?.active != true else { return }
            self.sendToOpen = true
        }
    }

    /// Stage typed or pasted text as a ClipDrop .txt file (plan section 5).
    func stageText(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let url = try ClipDrop.write(text, to: FileManager.default.temporaryDirectory)
            stage(urls: [url])
        } catch {
            notice = String(localized: "Could not stage the text: \(error.localizedDescription)", bundle: .language)
        }
    }

    func clearStaged() {
        staged = []
        sweepFolderZips()
    }

    var stagedBytesLabel: String {
        ByteCountFormatter.string(fromByteCount: staged.reduce(Int64(0)) { $0 + $1.size }, countStyle: .file)
    }

    /// Every paired device for the Send-to sheet: nearby ones first, then by name.
    var sendTargets: [SendTarget] {
        let nearby = Set(discoveredPeers.map(\.recipientHandle))
        return trustStore.all()
            .map { SendTarget(handle: $0.recipientHandle, name: $0.name, nearby: nearby.contains($0.recipientHandle)) }
            .sorted { a, b in
                if a.nearby != b.nearby { return a.nearby }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    /// Send the staged content to `handles`, each by the route that reaches it (plan section 8.1):
    /// the LAN when it is discovered here, the internet otherwise. Opens the transfer screen.
    func sendToDevices(_ handles: [String]) {
        guard ready, !staged.isEmpty, !handles.isEmpty else { return }
        if batch?.active == true {
            notice = String(localized: "Wait for the current send to finish, or stop it first.", bundle: .language)
            return
        }
        releaseBatchAccess()
        var specs: [TransferRunner.OutgoingFileSpec] = []
        for f in staged {
            if f.url.startAccessingSecurityScopedResource() { batchAccessed.append(f.url) }
            specs.append(.init(url: f.url, name: f.name, mime: manifestMime(for: f.url, size: f.size), size: f.size))
        }
        batchSpecs = specs
        var legs: [SendLeg] = []
        var seen = Set<String>()
        for h in handles where seen.insert(h).inserted {
            guard let device = trustStore.get(h) else { continue }
            let nearby = discoveredPeers.contains { $0.recipientHandle == h }
            legs.append(SendLeg(handle: h, name: device.name, route: (nearby || lanOnly) ? .nearby : .internet, state: .connecting))
        }
        guard !legs.isEmpty else { return }
        batch = OutgoingBatch(fileNames: staged.map(\.name), totalBytes: staged.reduce(Int64(0)) { $0 + $1.size }, legs: legs)
        sendToOpen = false
        sendToPreselect = []
        for leg in legs { startLeg(leg.handle) }
        // Let the Send-to sheet finish closing before the transfer screen comes up.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, self.batch != nil else { return }
            self.transferVisible = true
        }
    }

    private func startLeg(_ peer: String) {
        if let nearby = discoveredPeers.first(where: { $0.recipientHandle == peer }) {
            sendLan(nearby)
        } else {
            startInternetLeg(peer)
        }
    }

    private func startInternetLeg(_ peer: String) {
        if lanOnly {
            // No internet route to fall back to: say why instead of trying the relay.
            updateLeg(peer) { leg in
                leg.route = .nearby
                leg.state = .failed
                leg.progress = nil
                leg.error = String(localized: "\(leg.name) isn't on this network, and Local network only is on.", bundle: .language)
            }
            return
        }
        updateLeg(peer) { leg in
            leg.route = .internet
            leg.state = .connecting
            leg.progress = nil
            leg.error = nil
        }
        guard let wan else {
            updateLeg(peer) { $0.state = .failed; $0.error = String(localized: "WAN is unavailable on this device.", bundle: .language) }
            return
        }
        wan.sendWAN(files: batchSpecs, toPeerHandle: peer, senderName: deviceName, senderHandle: handle)
    }

    /// One LAN send. If it fails (discovery can be stale), the same files go over the internet.
    private func sendLan(_ peer: DiscoveredPeer) {
        let h = peer.recipientHandle
        let keys: LanSendKeys
        switch lanSendKeys(for: h) {
        case .success(let k):
            keys = k
        case .failure(let blocked):
            // Not post-quantum yet with this device: the internet route would say the same.
            updateLeg(h) { leg in
                leg.route = .nearby
                leg.state = .failed
                leg.progress = nil
                leg.error = self.pqBlockedMessage(h, pending: blocked.pending)
            }
            if blocked.pending, pairing != nil { pqExchange?.start(h, force: true) }
            return
        }
        let canceller = SendCanceller()
        lanCancellers[h] = canceller
        updateLeg(h) { leg in
            leg.route = .nearby
            leg.state = .connecting
            leg.progress = nil
            leg.error = nil
        }
        let throttle = ProgressThrottle()
        TransferRunner.send(
            to: peer.endpoint,
            peerRecipientHandle: h,
            senderDeviceName: deviceName,
            senderRecipientHandle: handle,
            files: batchSpecs,
            peerMaxWire: peer.maxWire,
            canceller: canceller,
            helloAuth: keys.helloAuth,
            peerPqPublicKey: keys.peerPq,
            onProgress: { done, total in
                guard throttle.shouldReport(done: done, total: total) else { return }
                let fraction = total > 0 ? Double(done) / Double(total) : 1
                Task { @MainActor in
                    self.updateLeg(h) { leg in
                        if leg.active { leg.state = .sending; leg.progress = fraction }
                    }
                }
            }
        ) { result in
            Task { @MainActor in
                self.lanCancellers[h] = nil
                if canceller.isCancelled {
                    self.updateLeg(h) { $0.state = .cancelled }
                    return
                }
                switch result {
                case .success:
                    self.updateLeg(h) { leg in leg.state = .sent; leg.progress = 1 }
                    self.sendTick += 1
                case .failure(let error as RefusedError) where error.reason == ReceiveGate.refusePq:
                    // The other side only takes post-quantum transfers from this device right now.
                    self.updateLeg(h) { leg in
                        leg.state = .failed
                        leg.error = String(localized: "\(leg.name) only takes post-quantum transfers from this device. Open RelayPony on both devices, then try again in a moment.", bundle: .language)
                    }
                    if self.pairing != nil { self.pqExchange?.start(h, force: true) }
                case .failure(let error) where error is RefusedError:
                    // It's there but doesn't have this device paired: no point trying the internet.
                    self.updateLeg(h) { leg in leg.state = .failed; leg.refused = true }
                case .failure:
                    self.startInternetLeg(h)
                }
            }
        }
    }

    /// Map a WAN send's phase onto its leg. Ignored for legs going over the LAN.
    private func onWanPhase(peer: String, phase: WanTransfer.SendPhase) {
        updateLeg(peer) { leg in
            guard leg.route != .nearby else { return }
            switch phase {
            case .connecting: leg.route = .internet; leg.state = .connecting
            case .direct: leg.route = .internetDirect; leg.state = .sending
            case .relay: leg.route = .internetRelay; leg.state = .sending
            case .sent: leg.state = .sent; leg.progress = 1
            case .failed: leg.state = .failed
            case .cancelled: leg.state = .cancelled
            }
        }
    }

    private func updateLeg(_ peer: String, _ change: (inout SendLeg) -> Void) {
        guard var b = batch, let i = b.legs.firstIndex(where: { $0.handle == peer }) else { return }
        change(&b.legs[i])
        batch = b
    }

    /// Try a device that didn't get the files again, by whichever route reaches it now.
    func retryLeg(_ peer: String) {
        guard let leg = batch?.legs.first(where: { $0.handle == peer }), !leg.active, !batchSpecs.isEmpty else { return }
        updateLeg(peer) { $0.refused = false }
        startLeg(peer)
    }

    /// The Stop button: end every send still running.
    func stopSending() {
        guard let b = batch else { return }
        for leg in b.legs where leg.active {
            if leg.route == .nearby {
                lanCancellers[leg.handle]?.cancel()
                updateLeg(leg.handle) { $0.state = .cancelled }
            } else {
                wan?.cancelSend(peer: leg.handle)
                updateLeg(leg.handle) { l in if l.active { l.state = .cancelled } }
            }
        }
    }

    /// Done on the transfer screen: the staged content is spent.
    func closeTransfer() {
        guard batch?.active != true else { return }
        transferVisible = false
        batch = nil
        staged = []
        batchSpecs = []
        releaseBatchAccess()
        sweepFolderZips()
    }

    /// "Send more": back to Home, with the same devices ticked for whatever is picked next.
    func sendMore() {
        let handles = Set(batch?.legs.map(\.handle) ?? [])
        closeTransfer()
        sendToPreselect = handles
    }

    private func releaseBatchAccess() {
        for url in batchAccessed { url.stopAccessingSecurityScopedResource() }
        batchAccessed = []
    }

    /// Phase 15: give small .txt files their real manifest mime (text/plain, or text/uri-list for
    /// a single link) so receivers can treat drops as drops. Everything else stays octet-stream,
    /// which is what the manifest carried for all files before this phase.
    private func manifestMime(for url: URL, size: Int64) -> String {
        guard url.pathExtension.lowercased() == "txt",
              size > 0, size <= Int64(ClipDrop.maxSniffBytes),
              let data = try? Data(contentsOf: url) else {
            return "application/octet-stream"
        }
        switch ClipDrop.sniff(data) {
        case .url: return ClipDrop.urlMime
        case .text: return ClipDrop.textMime
        case .none: return "application/octet-stream"
        }
    }
}

/// The LAN listener's decision on who it takes transfers from (PROTOCOL_v3.md section 9.2), safe
/// to call from the listener's background queue.
final class ReceiveGate: @unchecked Sendable {
    private let lock = NSLock()
    private let myScalar: Data
    private let myHandle: String
    private var pinned: [String: String] = [:]     // handle -> the name it was paired with
    private var acceptUnpaired = false
    private var seenTags: [Data: Int64] = [:]
    private let taggedKey = "relaypony.taggedPeers"
    private static let tagMemoryMs: Int64 = 20 * 60 * 1000

    /// A sender was refused: its handle and claimed name, for the Requests list.
    var onRefused: (@Sendable (_ handle: String, _ name: String) -> Void)?

    /// REFUSE reason: this device only takes post-quantum transfers from that sender.
    static let refusePq = "pq"

    private let pq: PqLink

    init(myScalar: Data, myHandle: String, pq: PqLink = .none) {
        self.myScalar = myScalar
        self.myHandle = myHandle
        self.pq = pq
    }

    func update(pinned devices: [PinnedDevice]) {
        lock.lock(); defer { lock.unlock() }
        pinned = Dictionary(devices.map { ($0.recipientHandle, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    func setAcceptUnpaired(_ on: Bool) {
        lock.lock(); acceptUnpaired = on; lock.unlock()
    }

    func pinnedName(_ handle: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return pinned[handle]
    }

    private func isTagged(_ handle: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: taggedKey) ?? []).contains(handle)
    }

    private func markTagged(_ handle: String) {
        var set = UserDefaults.standard.stringArray(forKey: taggedKey) ?? []
        if !set.contains(handle) { set.append(handle); UserDefaults.standard.set(set, forKey: taggedKey) }
    }

    /// Nil accepts; a reason refuses, and the sender is reported through `onRefused`.
    func decide(_ hello: WireProtocol.Hello) -> String? {
        let from = hello.recipientHandle
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        lock.lock()
        let isPinned = pinned[from] != nil
        let allowUnpaired = acceptUnpaired
        lock.unlock()

        if isPinned, let auth = hello.auth {
            // 5.0 (PROTOCOL_v4.md section 6): an RPH2 tail verifies under the pair's K5. An RPH1
            // tail is only taken from a device that has never sent a hybrid key, and not at all
            // when the user requires post-quantum: from anyone else it is a downgrade.
            let verified: Bool
            if auth.version == 2 {
                verified = pq.k5(from, info: PqPair.helloInfo).map { HelloAuth.verifyV2(k5Hello: $0, auth: auth, nowMs: now) } ?? false
            } else {
                if pq.requirePq || pq.mode(from) != .classic { return Self.refusePq }
                verified = HelloAuth.verify(myScalar: myScalar, myHandle: myHandle, claimedHandle: from, auth: auth, nowMs: now)
            }
            if verified, firstUse(auth.tag, now: now) {
                markTagged(from)
                return nil
            }
            return refuse(hello)
        }
        // A paired 3.x device sends no tag. Once a device has tagged, an untagged HELLO claiming to
        // be it is refused.
        if isPinned && !isTagged(from) { return nil }
        if !isPinned && allowUnpaired { return nil }
        return refuse(hello)
    }

    private func firstUse(_ tag: Data, now: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        seenTags = seenTags.filter { now - $0.value <= Self.tagMemoryMs }
        if seenTags[tag] != nil { return false }
        seenTags[tag] = now
        return true
    }

    private func refuse(_ hello: WireProtocol.Hello) -> String {
        onRefused?(hello.recipientHandle, String(hello.deviceName.prefix(64)))
        return "unpaired"
    }
}

// MARK: - 4.0 content: folders (PROTOCOL_v3 section 12)

extension TransferService {

    nonisolated private static var folderZipRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("folders", isDirectory: true)
    }

    nonisolated private static var extractRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("extracted", isDirectory: true)
    }

    /// Zip a folder from the folder picker in the background, then stage it like any file.
    func stageFolder(_ url: URL) {
        guard folderPrep == nil else { return }
        if folderZips.isEmpty && batch == nil {
            try? FileManager.default.removeItem(at: Self.folderZipRoot)
        }
        folderPrep = url.lastPathComponent
        folderGeneration += 1
        let generation = folderGeneration
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                TransferService.prepareFolder(url)
            }.value
            let current = generation == self.folderGeneration
            if current { self.folderPrep = nil }
            if let zip = outcome.zip {
                if current {
                    self.folderZips.insert(zip)
                    self.stage(urls: [zip])
                } else {
                    try? FileManager.default.removeItem(at: zip.deletingLastPathComponent())
                }
            } else if let problem = outcome.problem, current {
                self.notice = problem
            }
        }
    }

    /// The system zipper cannot be stopped part way; a cancelled folder is dropped when it is done.
    func cancelFolder() {
        folderGeneration += 1
        folderPrep = nil
    }

    nonisolated private static func prepareFolder(_ url: URL) -> (zip: URL?, problem: String?) {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        let measured = FolderZipper.measure(folder: url)
        if measured.entries > WireProtocol.maxManifestEntries {
            return (nil, String(localized: "This folder has more than \(WireProtocol.maxManifestEntries) items. Send a smaller folder.", bundle: .language))
        }
        if measured.files == 0 {
            return (nil, String(localized: "That folder has no files in it.", bundle: .language))
        }
        if measured.bytes > TransferLimits.maxTransferBytes {
            return (nil, String(localized: "This folder is too large to send.", bundle: .language))
        }
        let root = folderZipRoot
        let free = (try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? Int64.max
        if measured.bytes + TransferLimits.freeSpaceMarginBytes > free {
            return (nil, String(localized: "Not enough free space on this device to prepare that folder.", bundle: .language))
        }
        do {
            return (try FolderZipper.zip(folder: url, into: root), nil)
        } catch {
            return (nil, String(localized: "Couldn't read that folder.", bundle: .language))
        }
    }

    /// Delete folder zips nothing staged or sending refers to any more.
    func sweepFolderZips() {
        let inUse = Set(staged.map(\.url)).union(batchSpecs.map(\.url))
        for zip in folderZips where !inUse.contains(zip) {
            try? FileManager.default.removeItem(at: zip.deletingLastPathComponent())
            folderZips.remove(zip)
        }
    }

    /// Extract a received zip into a temporary folder (section 12.4), then offer it to Files.
    func extractFolder(_ file: TransferRunner.ReceivedFileInfo) {
        guard extractingURL == nil else { return }
        extractingURL = file.url
        let zipURL = file.url, name = file.name
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                TransferService.runExtract(zip: zipURL, name: name)
            }.value
            self.extractingURL = nil
            if let folder = outcome.folder {
                self.filesStatus = outcome.skipped > 0
                    ? String(localized: "Extracted \(outcome.files) file(s) from \(name). Left out \(outcome.skipped) link(s) or system file(s).", bundle: .language)
                    : String(localized: "Extracted \(outcome.files) file(s) from \(name).", bundle: .language)
                self.extractedFolder = folder
            } else {
                self.filesStatus = outcome.problem ?? ""
            }
        }
    }

    /// The export sheet closed: the temporary copy is no longer needed.
    func finishExport(saved: Bool) {
        if let folder = extractedFolder {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
        }
        extractedFolder = nil
        filesStatus = saved
            ? String(localized: "Folder saved to Files.", bundle: .language)
            : String(localized: "Folder not saved.", bundle: .language)
    }

    nonisolated private static func runExtract(zip: URL, name: String) -> (folder: URL?, files: Int, skipped: Int, problem: String?) {
        let fm = FileManager.default
        try? fm.removeItem(at: extractRoot)
        do {
            let source = try FileZipSource(url: zip)
            let plan = try SafeZip.plan(source, archiveName: name,
                                        limits: .forDevice(directory: fm.temporaryDirectory))
            if plan.files.isEmpty {
                return (nil, 0, 0, String(localized: "There is nothing to extract in \(name).", bundle: .language))
            }
            let holder = extractRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let folder = holder.appendingPathComponent(plan.root, isDirectory: true)
            let base = folder.standardizedFileURL.path + "/"
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for dir in plan.dirs {
                    try fm.createDirectory(at: folder.appendingPathComponent(dir, isDirectory: true),
                                           withIntermediateDirectories: true)
                }
                try SafeZip.extract(source, plan: plan) { entry in
                    let url = folder.appendingPathComponent(entry.path)
                    // SafeZip already refuses anything that leaves the root; this is the backstop.
                    guard url.standardizedFileURL.path.hasPrefix(base) else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    return try FileZipSink(url: url)
                }
            } catch {
                try? fm.removeItem(at: holder)
                throw error
            }
            return (folder, plan.files.count, plan.skipped, nil)
        } catch let refusal as UnsafeArchiveError {
            let why: String
            switch refusal.reason {
            case .unsafePath: why = String(localized: "it tries to put files outside its folder", bundle: .language)
            case .encrypted: why = String(localized: "it is password protected", bundle: .language)
            case .unsupportedMethod: why = String(localized: "it uses a kind of compression RelayPony doesn't support", bundle: .language)
            case .tooLarge, .tooManyEntries, .tooDeep: why = String(localized: "it is too large or too deeply nested", bundle: .language)
            case .noSpace: why = String(localized: "there isn't enough free space", bundle: .language)
            default: why = String(localized: "it is damaged or not a standard zip", bundle: .language)
            }
            return (nil, 0, 0, String(localized: "Couldn't extract \(name): \(why).", bundle: .language))
        } catch {
            return (nil, 0, 0, String(localized: "Couldn't extract \(name): a file couldn't be written.", bundle: .language))
        }
    }
}

// MARK: - 4.0 share extension handoff (plan section 17)

extension TransferService {

    nonisolated private static var sharedRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("shared", isDirectory: true)
    }

    /// Take what the share extension left in the App Group and open the Send-to sheet with it.
    /// Called when the app is opened by the extension and whenever it comes to the front, so a
    /// share still gets picked up if the extension couldn't open the app.
    func takeSharedItems() {
        guard ready, folderPrep == nil, let root = ShareHandoff.root() else { return }
        let batches = ShareHandoff.pending(in: root)
        guard let newest = batches.last else { return }
        // An older batch the app never got to was replaced by the newer share.
        for old in batches.dropLast() { try? FileManager.default.removeItem(at: old) }

        // Earlier shares nothing refers to any more.
        if staged.isEmpty, batch == nil {
            try? FileManager.default.removeItem(at: Self.sharedRoot)
        }

        let items: [URL]
        do {
            items = try ShareHandoff.take(newest, into: Self.sharedRoot)
        } catch {
            try? FileManager.default.removeItem(at: newest)
            notice = String(localized: "Couldn't open what was shared.", bundle: .language)
            return
        }
        let isFolder: (URL) -> Bool = { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        let folders = items.filter(isFolder)
        let files = items.filter { !isFolder($0) }
        if folders.count == 1, files.isEmpty {
            stageFolder(folders[0])
            return
        }
        if !folders.isEmpty {
            notice = String(localized: "Folders are sent one at a time, so the folder was left out.", bundle: .language)
        }
        stage(urls: files)
    }
}

#if DEBUG
// Store-screenshot demo mode (see Demo.swift). Same file as the service so it can reach the
// private(set) state the simulator cannot provide on its own.
extension TransferService {
    /// Show "Ready to receive" whatever the simulator's network looks like.
    @MainActor
    func demoForceReady() {
        wifiAvailable = true
        isListening = true
    }
}
#endif

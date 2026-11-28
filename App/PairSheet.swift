//
//  PairSheet.swift
//  RelayPony
//
//  4.0 pairing (PROTOCOL_v3.md sections 3, 4 and 7, plan section 6.3): the pair sheet with its QR
//  code, Scan and Word code tabs, the code comparison prompts on both devices, and pair-and-send.
//  PairingModel holds the state; the network side stays in RelayPonyKit's PairingService and
//  WordCodePairing. Mirrors the Android PairingController and PairSheet.
//

import SwiftUI
import Combine
import AVFoundation
import UIKit
import RelayPonyKit

// MARK: - Model

@MainActor
final class PairingModel: ObservableObject {
    enum Tab: Hashable { case qr, scan, word }

    enum Prompt: Identifiable {
        /// Someone scanned this device's QR: compare and Confirm or Cancel.
        case confirm(PairingFlow.Shower.Pending)
        /// This device scanned a QR and waits for the other to confirm.
        case waiting(name: String, code: String, nonceB: Data)
        case paired(name: String, oneWay: Bool)
        case declined(String)
        case noAnswer(String)
        case problem(String)
        /// The other device unpaired this one (section 4.7).
        case unpairedBy(String)

        var id: String {
            switch self {
            case .confirm(let p): return "confirm-\(p.code)"
            case .waiting(_, let code, _): return "waiting-\(code)"
            case .paired(let name, _): return "paired-\(name)"
            case .declined(let name): return "declined-\(name)"
            case .noAnswer(let name): return "noanswer-\(name)"
            case .problem(let text): return "problem-\(text)"
            case .unpairedBy(let name): return "unpaired-\(name)"
            }
        }
    }

    enum WordCode: Equatable {
        case working
        case showing(code: String, relay: String)
        case failed(String)
    }

    @Published var sheetOpen = false
    @Published var tab: Tab = .qr
    @Published private(set) var prompt: Prompt?
    @Published private(set) var qr: QrPayloadV2?
    @Published private(set) var word: WordCode?

    // Wired by TransferService.
    var service: () -> PairingService? = { nil }
    var setListening: (Bool) -> Void = { _ in }
    var onPinned: (_ handle: String, _ name: String) -> Void = { _, _ in }
    var pinWordCodePeer: (PakeDetails) -> Void = { _ in }
    var makeWordCode: () -> WordCodePairing? = { nil }
    /// Local network only is on, so the word-code tab explains why it is off.
    var isLanOnly: () -> Bool = { false }
    var myHandle = ""
    /// Starts the transfer to a device the moment it is pinned (section 4.6).
    var onPairAndSend: (String) -> Void = { _ in }

    private var sendAfterPair = false
    private var surfaces = 0
    private var listening = false
    private var lingerTask: Task<Void, Never>?
    private var wordTask: Task<Void, Never>?
    private var wordGen = 0

    func open(_ tab: Tab = .qr, sendAfter: Bool = false) {
        self.tab = tab
        sendAfterPair = sendAfter
        sheetOpen = true
    }

    func close() {
        sheetOpen = false
        switch word {
        case .working?, .showing?: cancelWordCode()
        case .failed?: word = nil
        case nil: break
        }
    }

    // MARK: Listening while pairing

    /// The pair sheet appeared (true) or went away (false).
    func surfaceVisible(_ visible: Bool) {
        surfaces = max(0, surfaces + (visible ? 1 : -1))
        updateListening()
    }

    private var wantsListening: Bool {
        if surfaces > 0 { return true }
        switch prompt {
        case .confirm?, .waiting?: return true
        default: return false
        }
    }

    /// Listening stays up while the sheet is open or a comparison is pending, and for 30 seconds
    /// after, so a pair-and-send from the other device still finds this one.
    private func updateListening() {
        if wantsListening {
            lingerTask?.cancel()
            lingerTask = nil
            if !listening {
                listening = true
                setListening(true)
            }
        } else if listening, lingerTask == nil {
            lingerTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !Task.isCancelled, !self.wantsListening else { return }
                self.listening = false
                self.lingerTask = nil
                self.setListening(false)
            }
        }
    }

    // MARK: QR code (section 3)

    func qrRemainingMs() -> Int64 { service()?.qrRemainingMs() ?? 0 }

    /// A fresh QR. Retires the one on screen.
    func refreshQr() { qr = service()?.showQr() }

    /// A fresh QR if there is none or it has expired or been used, unless a comparison is up.
    func ensureQr() {
        if case .confirm? = prompt { return }
        if qr == nil || qrRemainingMs() == 0 { refreshQr() }
    }

    // MARK: Prompts (section 4.3)

    private func setPrompt(_ p: Prompt?) {
        prompt = p
        updateListening()
    }

    /// A QR the camera read.
    func onScanned(_ text: String) {
        guard prompt == nil, let service = service() else { return }
        do {
            try service.onScanned(text)
        } catch {
            let own = !myHandle.isEmpty && text.contains(myHandle)
            setPrompt(.problem(own
                ? String(localized: "That's this device's own code. Scan the other device instead.", bundle: .language)
                : String(localized: "That isn't a RelayPony pairing code.", bundle: .language)))
        }
    }

    func onEvent(_ ev: PairingService.Event) {
        switch ev {
        case .request(let pending):
            setPrompt(.confirm(pending))
        case .waiting(let name, let code, let nonceB):
            setPrompt(.waiting(name: name, code: code, nonceB: nonceB))
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(PairingFlow.validityMs) * 1_000_000)
                guard let self, case .waiting(let n, _, let nb)? = self.prompt, nb == nonceB else { return }
                self.service()?.cancelWaiting(nonceB: nonceB)
                self.setPrompt(.noAnswer(n))
            }
        case .paired(let handle, let name):
            pinned(handle: handle, name: name, oneWay: false)
        case .pairedOneWay(let handle, let name):
            pinned(handle: handle, name: name, oneWay: true)
        case .declined:
            if case .waiting(let name, _, _)? = prompt { setPrompt(.declined(name)) } else { setPrompt(.declined("")) }
        case .routeUpdated:
            break
        case .unpaired(_, let name):
            // Don't cover a code comparison that is in progress.
            if prompt == nil { setPrompt(.unpairedBy(name)) }
        }
    }

    /// The user answered a confirm prompt.
    func answer(_ accept: Bool) {
        guard case .confirm(let pending)? = prompt else { return }
        setPrompt(nil)
        try? service()?.confirm(pending, accept: accept)
    }

    /// The user gave up waiting for the other device.
    func cancelWaiting() {
        guard case .waiting(_, _, let nonceB)? = prompt else { return }
        service()?.cancelWaiting(nonceB: nonceB)
        setPrompt(nil)
    }

    func dismissPrompt() {
        switch prompt {
        case .confirm?: answer(false)
        case .waiting?: cancelWaiting()
        default: setPrompt(nil)
        }
    }

    private func pinned(handle: String, name: String, oneWay: Bool) {
        onPinned(handle, name)
        let send = sendAfterPair
        sendAfterPair = false
        sheetOpen = false
        if send {
            // The transfer screen takes over, so no "Paired" alert on top of it.
            setPrompt(nil)
            onPairAndSend(handle)
        } else {
            // Let the sheet (and any alert) finish going away before the next alert comes up.
            setPrompt(nil)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                self?.setPrompt(.paired(name: name, oneWay: oneWay))
            }
        }
    }

    // MARK: Word codes (section 7)

    /// Side A: get a code from this device's relay, show it, and wait for the other device.
    func showWordCode() {
        guard let wc = makeWordCode() else { return }
        wordGen += 1
        let gen = wordGen
        word = .working
        wordTask?.cancel()
        wordTask = Task { [weak self] in
            do {
                let shown = try await wc.claim()
                guard let self, gen == self.wordGen else { return }
                self.word = .showing(code: shown.code, relay: shown.relay)
                let result = await wc.runAsA(shown)
                self.finishWordCode(gen, result)
            } catch {
                guard let self, gen == self.wordGen else { return }
                self.word = .failed(String(localized: "Can't reach the relay, or it needs updating for word codes. QR pairing still works.", bundle: .language))
            }
        }
    }

    /// Side B: pair with a code typed (or auto-typed) from the other device.
    func enterWordCode(_ code: String, relay: String) {
        guard let wc = makeWordCode() else { return }
        wordGen += 1
        let gen = wordGen
        word = .working
        wordTask?.cancel()
        let normalized = RelayUrls.normalize(relay)
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        wordTask = Task { [weak self] in
            let result = await wc.runAsB(code: typed, relay: normalized)
            self?.finishWordCode(gen, result)
        }
    }

    /// Stop the current attempt. Side A releases its nameplate on the way out.
    func cancelWordCode() {
        wordGen += 1
        wordTask?.cancel()
        wordTask = nil
        word = nil
    }

    func resetWordCode() { word = nil }

    private func finishWordCode(_ gen: Int, _ result: WordCodePairing.Result) {
        guard gen == wordGen else { return }
        switch result {
        case .paired(let peer):
            word = nil
            pinWordCodePeer(peer)
            pinned(handle: peer.handle, name: peer.name, oneWay: false)
        case .mismatch:
            word = .failed(String(localized: "That code didn't match. Check it and try again.", bundle: .language))
        case .timeout:
            word = .failed(String(localized: "Code not found or expired.", bundle: .language))
        case .cancelled:
            word = nil
        case .failed(let reason):
            word = .failed(Self.describe(reason))
        }
    }

    /// The kit's failure reasons, or the relay message for anything else (a network error).
    private static func describe(_ reason: String) -> String {
        switch reason {
        case "That isn't a pairing code.": return String(localized: "That isn't a pairing code.", bundle: .language)
        case "That's this device's own code.": return String(localized: "That's this device's own code.", bundle: .language)
        case "The other device sent something unexpected.":
            return String(localized: "The other device sent something unexpected. Try again with a new code.", bundle: .language)
        default: return String(localized: "Can't reach the relay. Check your connection or your relay setting.", bundle: .language)
        }
    }
}

// MARK: - Sheet

struct PairSheet: View {
    @ObservedObject var pair: PairingModel
    @ObservedObject var service: TransferService

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $pair.tab) {
                    Text("QR code").tag(PairingModel.Tab.qr)
                    Text("Scan").tag(PairingModel.Tab.scan)
                    Text("Word code").tag(PairingModel.Tab.word)
                }
                .pickerStyle(.segmented)
                .padding()

                ScrollView {
                    Group {
                        switch pair.tab {
                        case .qr: PairQrPanel(pair: pair, service: service)
                        case .scan: PairScanPanel(pair: pair)
                        case .word:
                            if pair.isLanOnly() {
                                Text("Word codes go through the relay, so they are off while Local network only is on. Pair with a QR code instead.")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                WordCodePanel(pair: pair)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("Pair a device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { pair.close() }
                }
            }
        }
        .onAppear { pair.surfaceVisible(true) }
        .onDisappear { pair.surfaceVisible(false) }
        .modifier(PairPromptsModifier(pair: pair, active: true))
    }
}

/// This device's pairing QR (v2), refreshed when it expires or is used, with the time left and a
/// way to show the older one-way QR for a device still on RelayPony 3.
struct PairQrPanel: View {
    @ObservedObject var pair: PairingModel
    @ObservedObject var service: TransferService
    var maxSize: CGFloat = 260

    @State private var legacy = false
    @State private var remaining: Int64 = 0
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var qrText: String? {
        if legacy { return service.myQrString }
        return try? pair.qr?.encode()
    }

    private var timeLeft: String {
        let secs = (remaining + 999) / 1000
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }

    var body: some View {
        VStack(spacing: 14) {
            Text(LocalizedStringKey(legacy
                ? "For a device still on RelayPony 3. It pairs one way: that device can send to this one. Update it to RelayPony 4 to pair both ways."
                : "On the other device, tap the pair icon, then Scan, and point it at this code."))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let text = qrText, let image = QRImage.generate(from: text) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxSize, maxHeight: maxSize)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityLabel("Pairing QR")
            } else {
                ProgressView().frame(height: maxSize)
            }

            Text("This device: \(service.myDeviceName)")
                .font(.subheadline)

            if !legacy {
                HStack(spacing: 12) {
                    Text("Code expires in \(timeLeft)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button("New code") { pair.refreshQr() }
                        .font(.footnote)
                }
            }

            Button {
                legacy.toggle()
            } label: {
                Text(LocalizedStringKey(legacy ? "Show the current code" : "Other device on RelayPony 3? Show the older code"))
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            pair.ensureQr()
            remaining = pair.qrRemainingMs()
        }
        .onReceive(timer) { _ in
            pair.ensureQr()
            remaining = pair.qrRemainingMs()
        }
    }
}

/// The camera, with the permission asked for here and a way out to word codes (plan section 10).
struct PairScanPanel: View {
    @ObservedObject var pair: PairingModel
    @State private var auth = AVCaptureDevice.authorizationStatus(for: .video)
    /// Bumped to rebuild the scanner (it reads one code per instance) after a prompt closes.
    @State private var scanID = 0

    var body: some View {
        VStack(spacing: 14) {
            switch auth {
            case .authorized:
                QRScannerView { text in pair.onScanned(text) }
                    .id(scanID)
                    .frame(height: 340)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                Text("Point the camera at the other device's code.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .notDetermined:
                Text("RelayPony uses the camera only to read the other device's pairing code.")
                    .multilineTextAlignment(.center)
                Button {
                    AVCaptureDevice.requestAccess(for: .video) { _ in
                        DispatchQueue.main.async { auth = AVCaptureDevice.authorizationStatus(for: .video) }
                    }
                } label: {
                    Label("Allow camera", systemImage: "camera.fill")
                }
                .buttonStyle(GradientButtonStyle())
                Button("Use a word code") { pair.tab = .word }
            default:
                Text("Camera access is off for RelayPony. Turn it on in Settings, or pair with a word code instead.")
                    .multilineTextAlignment(.center)
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    Label("Open Settings", systemImage: "gearshape")
                }
                .buttonStyle(GradientButtonStyle())
                Button("Use a word code") { pair.tab = .word }
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: pair.prompt == nil) { _, idle in
            if idle { scanID += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            auth = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }
}

/// Word codes (section 7): show one, or type one from the other device.
struct WordCodePanel: View {
    @ObservedObject var pair: PairingModel
    @State private var code = ""
    @State private var relay = ""
    @State private var showRelay = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch pair.word {
            case .working?:
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Connecting…")
                }
                Button("Cancel") { pair.cancelWordCode() }
            case .showing(let shown, let relayURL)?:
                Text("Your code").font(.caption).foregroundStyle(.secondary)
                Text(shown)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Brand.violet)
                    .textSelection(.enabled)
                if !relayURL.isEmpty {
                    Text("on \(relayURL.replacingOccurrences(of: "https://", with: ""))")
                        .font(.subheadline)
                }
                Text("Type this on the other device under Pair, Word code. It works once, for 10 minutes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button {
                        UIPasteboard.general.string = shown
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    Button("Cancel", role: .cancel) { pair.cancelWordCode() }
                }
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for the other device…").font(.footnote).foregroundStyle(.secondary)
                }
            case .failed(let message)?:
                Text(message).foregroundStyle(.red)
                Button("Try again") { pair.resetWordCode() }
                    .buttonStyle(GradientButtonStyle())
            case nil:
                Text("No camera, or not in the same room? One device shows a short code and the other types it in.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    pair.showWordCode()
                } label: {
                    Text("Show a code")
                }
                .buttonStyle(GradientButtonStyle())

                Divider().padding(.vertical, 4)

                Text("Got a code from the other device?").font(.headline)
                // No secure field and no input restrictions: a password manager's keyboard or
                // AutoFill must be able to type the code (plan section 7.3).
                TextField("47-lantern-orbit-maple", text: $code)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.go)
                    .onSubmit { if !code.isEmpty { pair.enterWordCode(code, relay: relay) } }
                if showRelay {
                    TextField("relay.example.com", text: $relay)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                } else {
                    Button("The other device uses its own relay server") { showRelay = true }
                        .font(.footnote)
                }
                Button {
                    pair.enterWordCode(code, relay: relay)
                } label: {
                    Text("Pair")
                }
                .buttonStyle(GradientButtonStyle())
                .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Prompts

/// The pairing prompts (section 4.3) as alerts. Attached both at the app root and inside the pair
/// sheet, with `active` choosing which one presents, since an alert can't show from under a sheet.
struct PairPromptsModifier: ViewModifier {
    @ObservedObject var pair: PairingModel
    let active: Bool

    func body(content: Content) -> some View {
        content.alert(
            pair.prompt.map(title) ?? "",
            isPresented: Binding(get: { active && pair.prompt != nil }, set: { _ in }),
            presenting: pair.prompt
        ) { p in
            switch p {
            case .confirm:
                Button("Confirm") { pair.answer(true) }
                Button("Cancel", role: .cancel) { pair.answer(false) }
            case .waiting:
                Button("Cancel", role: .cancel) { pair.cancelWaiting() }
            default:
                Button("OK", role: .cancel) { pair.dismissPrompt() }
            }
        } message: { p in
            Text(message(p))
        }
    }

    private func title(_ p: PairingModel.Prompt) -> String {
        switch p {
        case .confirm(let pending): return String(localized: "Pair with \(pending.request.name)?", bundle: .language)
        case .waiting(let name, _, _): return String(localized: "Waiting for \(name)", bundle: .language)
        case .paired(let name, _): return String(localized: "Paired with \(name)", bundle: .language)
        case .declined: return String(localized: "Pairing cancelled", bundle: .language)
        case .noAnswer: return String(localized: "No answer", bundle: .language)
        case .problem: return String(localized: "Can't pair", bundle: .language)
        case .unpairedBy: return String(localized: "Unpaired", bundle: .language)
        }
    }

    private func message(_ p: PairingModel.Prompt) -> String {
        switch p {
        case .confirm(let pending):
            let name = pending.request.name
            return SasV2.display(pending.code) + "\n\n"
                + String(localized: "Only confirm if \(name) shows this same number. If it isn't right in front of you, cancel and use a word code instead.", bundle: .language)
        case .waiting(let name, let code, _):
            return SasV2.display(code) + "\n\n"
                + String(localized: "Check that \(name) shows the same number, then confirm there.", bundle: .language)
        case .paired(let name, let oneWay):
            return oneWay
                ? String(localized: "\(name) is on an older RelayPony, so this pairing is one way: you can send to it. Update it to RelayPony 4 to pair both ways.", bundle: .language)
                : String(localized: "You can send to each other now, nearby or over the internet.", bundle: .language)
        case .declined(let name):
            return name.isEmpty
                ? String(localized: "Pairing was cancelled on the other device.", bundle: .language)
                : String(localized: "Pairing was cancelled on \(name).", bundle: .language)
        case .noAnswer(let name):
            return String(localized: "\(name) didn't confirm in time. Try again.", bundle: .language)
        case .problem(let text):
            return text
        case .unpairedBy(let name):
            return String(localized: "\(name) unpaired from this device. To send to each other again, pair again.", bundle: .language)
        }
    }
}

#if DEBUG
// Store-screenshot demo mode (see Demo.swift): a word code on screen without a relay round trip.
extension PairingModel {
    func demoShowWordCode(_ code: String, relay: String) {
        word = .showing(code: code, relay: relay)
    }
}
#endif

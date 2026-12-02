//
//  SettingsView.swift
//  RelayPony
//
//  Settings: everyday options (device name, language, receiving, help, about), with Advanced at
//  the bottom for paired devices and unpairing, the older code check, identity, backups and the
//  relay server (plan sections 11 and 12). The paired list and unpairing read and write the same
//  trust store the pairing and send paths use, so it stays in step with what you actually pinned.
//
//  Phase 15 adds the Receiving section with the auto-copy toggle for text drops.
//

import SwiftUI
import UIKit
import RelayPonyKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var model: IdentityModel
    @ObservedObject var service: TransferService
    @EnvironmentObject private var i18n: LocalizationManager
    @AppStorage("deviceName") private var deviceName = ""
    @AppStorage("onboardingCompleted") private var onboardingCompleted = false
    @AppStorage("autoCopyTextDrops") private var autoCopyTextDrops = false
    @AppStorage("autoSavePhotos") private var autoSavePhotos = false

    @State private var passPrompt: PassPrompt?
    @State private var exportDocument: BackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var importURL: URL?
    @State private var exportFilename = "relaypony-identity.age"
    @State private var importIsAddresses = false
    @State private var relayURLText = RelayConfig.baseURL.absoluteString
    @State private var relaySaved = ""
    @State private var unpairCandidate: PinnedDevice?

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section {
                TextField("Device name", text: $deviceName,
                          prompt: Text(LocalizedStringKey(UIDevice.current.userInterfaceIdiom == .pad ? "My iPad" : "My iPhone")))
                    .textInputAutocapitalization(.words)
            } header: {
                Text("This device")
            } footer: {
                Text("Devices you pair with from now on see this name. Devices already paired keep the name they have for this one.")
            }

            Section {
                Picker(selection: $i18n.selection) {
                    Text(LocalizationManager.displayName("system")).tag("system")
                    ForEach(LocalizationManager.supported, id: \.self) { code in
                        Text(LocalizationManager.displayName(code)).tag(code)
                    }
                } label: {
                    Text("Language")
                }
            }

            Section {
                Toggle(isOn: $service.lanOnly) {
                    Text("Local network only")
                }
            } footer: {
                Text("No relay or internet connections. Send and receive only with devices on the same network. Word codes are off, so pair with a QR code.")
            }

            Section {
                Toggle(isOn: $autoCopyTextDrops) {
                    Text("Auto-copy text drops")
                }
                Toggle(isOn: $autoSavePhotos) {
                    Text("Auto-save images to Photos")
                }
            } header: {
                Text("Receiving")
            } footer: {
                Text("These apply to files from paired devices: text and link drops copy to your clipboard, and received images save to Photos.")
            }

            Section {
                NavigationLink {
                    AdvancedView(model: model, service: service)
                } label: {
                    iconRow("Advanced", "Paired devices, relay server, identity and backups", "slider.horizontal.3", .secondary)
                }
            } footer: {
                Text("Unpair a device, change the relay server, or back up this device's identity.")
            }

            Group {
            Section("Help") {
                Link(destination: URL(string: "https://relaypony.app/support")!) {
                    iconRow("Help & FAQ", nil, "questionmark.circle.fill", .blue)
                }
                Link(destination: URL(string: "https://apps.apple.com/us/app/relaypony-file-transfer/id6785085525?action=write-review")!) {
                    iconRow("Rate RelayPony on the App Store", nil, "star.fill", .yellow)
                }
                Link(destination: feedbackURL) {
                    iconRow("Send feedback", nil, "envelope.fill", .purple)
                }
                Link(destination: URL(string: "https://relaypony.app/privacy")!) {
                    iconRow("Privacy policy", nil, "hand.raised.fill", .green)
                }
                Link(destination: URL(string: "https://relaypony.app/security")!) {
                    iconRow("Security & encryption", nil, "lock.shield.fill", .indigo)
                }
            }

            Section {
                Link(destination: URL(string: "https://pgpony.app")!) {
                    iconRow("PGPony", "OpenPGP encryption for your phone", "lock.fill", .indigo)
                }
                Link(destination: URL(string: "https://agepony.com")!) {
                    iconRow("AgePony", "Simple, modern file encryption (age)", "lock.fill", .indigo)
                }
                Link(destination: URL(string: "https://quorumpony.com")!) {
                    iconRow("QuorumPony", "Quorum key backup & recovery", "person.3.fill", .teal)
                }
                Link(destination: URL(string: "https://carrierpony.com")!) {
                    iconRow("CarrierPony", "PGP chat and encrypted files", "bubble.left.and.bubble.right.fill", .green)
                }
                Link(destination: URL(string: "https://burnpony.app")!) {
                    iconRow("BurnPony", "Self-destructing encrypted messages", "flame.fill", .orange)
                }
                Link(destination: URL(string: "https://vaultpony.app")!) {
                    iconRow("VaultPony", "Encrypted vault for your files", "lock.rectangle.stack.fill", .brown)
                }
                Link(destination: URL(string: "https://passpony.app")!) {
                    iconRow("PassPony", "Password manager", "key.fill", .yellow)
                }
                Link(destination: URL(string: "https://scrubpony.app")!) {
                    iconRow("ScrubPony", "Strip metadata from your files", "eraser.fill", .pink)
                }
                Link(destination: URL(string: "https://tappony.app")!) {
                    iconRow("TapPony", "NFC tags that send webhooks", "sensor.tag.radiowaves.forward.fill", .blue)
                }
                Link(destination: URL(string: "https://pony.norsehor.se")!) {
                    iconRow("See the full pony family", "Every NorseHorse app in one place", "square.grid.2x2.fill", .indigo)
                }
                Link(destination: URL(string: "https://github.com/norsehorse-dev/RelayPonyiOS")!) {
                    iconRow("Source code on GitHub", "Open source (Apache-2.0). The full app", "chevron.left.forwardslash.chevron.right", .primary)
                }
            } header: {
                Text("More from NorseHorse")
            } footer: {
                Text("Other apps from the same developer.")
            }

            Section {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(version).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Compatibility")
                    Spacer()
                    Text("iOS 17.6+").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Encryption")
                    Spacer()
                    Text("age (X25519)").foregroundStyle(.secondary)
                }
                HStack {
                    Text("Transport")
                    Spacer()
                    Text("PonyDirect").foregroundStyle(.secondary)
                }
                Link(destination: URL(string: "https://relaypony.app/open-source")!) {
                    iconRow("Licenses", nil, "doc.plaintext.fill", .secondary)
                }
                Button("Show intro again") {
                    onboardingCompleted = false
                }
            } header: {
                Text("About")
            } footer: {
                Text("RelayPony sends files straight between your devices, on your network or over the internet, end-to-end encrypted. Free, no account.")
            }

            if let errorMessage = model.errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            }
        }
        .navigationTitle("Settings")
    }

    /// A settings row: leading tinted SF Symbol, a primary title, and an optional secondary caption.
    /// Shared by the Help, More-from-NorseHorse, relay and About link rows so they read as one set.
    private func iconRow(_ title: String, _ note: String?, _ systemImage: String, _ tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).foregroundStyle(.primary)
                if let note {
                    Text(LocalizedStringKey(note)).font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: systemImage).foregroundStyle(tint)
        }
    }

    /// A pre-filled feedback email (mailto) that carries the app version in the subject.
    private var feedbackURL: URL {
        let subject = "RelayPony iOS Feedback (\(version))"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return URL(string: "mailto:norsehorse@norsehor.se?subject=\(subject)")
            ?? URL(string: "mailto:norsehorse@norsehor.se")!
    }
}

/// Advanced (plan section 12): paired devices with Unpair, the older code check for RelayPony 3
/// devices, identity (key, inbox, backups) and the relay server. Moved out of everyday Settings.
struct AdvancedView: View {
    @ObservedObject var model: IdentityModel
    @ObservedObject var service: TransferService

    @State private var passPrompt: PassPrompt?
    @State private var exportDocument: BackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var importURL: URL?
    @State private var exportFilename = "relaypony-identity.age"
    @State private var importIsAddresses = false
    @State private var relayURLText = RelayConfig.baseURL.absoluteString
    @State private var relaySaved = ""
    @State private var unpairCandidate: PinnedDevice?
    @State private var renameCandidate: PinnedDevice?
    @State private var renameDraft = ""
    @State private var deviceQuery = ""
    @State private var verifyPeer: TransferService.ScannedPeer?
    @State private var confirmRotate = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Public key")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(LocalizedStringKey(model.recipientHandle.isEmpty ? "unavailable" : model.recipientHandle))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Post-quantum key (fingerprint)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(LocalizedStringKey(service.pqFingerprint.isEmpty ? "unavailable" : service.pqFingerprint))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                Button {
                    UIPasteboard.general.string = model.recipientHandle
                    service.notice = String(localized: "Copied to clipboard", bundle: .language)
                } label: {
                    Label("Copy key", systemImage: "doc.on.doc")
                }
                Button {
                    confirmRotate = true
                } label: {
                    Label("New inbox", systemImage: "arrow.triangle.2.circlepath")
                }
            } header: {
                Text("Identity")
            } footer: {
                Text("Your key is the age recipient other devices encrypt to. A new inbox gives this device a new private relay mailbox; paired devices learn it the next time you send to them.")
            }

            Section("Paired devices") {
                if service.pairedDevices.isEmpty {
                    Text("No paired devices yet")
                        .foregroundStyle(.secondary)
                } else {
                    let searchable = service.pairedDevices.count >= DeviceSearch.minimumCount
                    let shown = searchable ? service.pairedDevices.filter {
                        DeviceSearch.matches(deviceQuery, fields: [$0.name, service.givenName($0.recipientHandle)])
                    } : service.pairedDevices
                    if searchable {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Search devices", text: $deviceQuery)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                            if !deviceQuery.isEmpty {
                                Button {
                                    deviceQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Clear search")
                            }
                        }
                        if shown.isEmpty {
                            Text("No device matches \"\(deviceQuery.trimmingCharacters(in: .whitespaces))\".")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(shown, id: \.recipientHandle) { device in
                        HStack(spacing: 12) {
                            TrustBadge(paired: true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                Text(device.recipientHandle)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if service.isPostQuantum(device.recipientHandle) {
                                    Text("Post-quantum pairing")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("Not post-quantum yet. It switches by itself once both devices have RelayPony 5.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Menu {
                                Button {
                                    renameDraft = device.name
                                    renameCandidate = device
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    unpairCandidate = device
                                } label: {
                                    Label("Unpair", systemImage: "xmark.circle")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.title3)
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("Options for \(device.name)"))
                        }
                    }
                    .onDelete { offsets in
                        unpairCandidate = offsets.first.map { shown[$0] }
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(get: { service.acceptUnpaired }, set: { service.acceptUnpaired = $0 })) {
                    Text("Accept from unpaired nearby devices")
                }
            } footer: {
                Text("Off by default. When on, any device on your network can send to this one, labelled as not paired.")
            }

            Section {
                Toggle(isOn: Binding(get: { service.requirePq }, set: { service.requirePq = $0 })) {
                    Text("Require post-quantum")
                }
            } footer: {
                Text("Off by default. When on, this device only sends to and receives from paired devices whose pairing is post-quantum, and a paired device can't change its post-quantum key without pairing again.")
            }

            Section {
                let _ = service.trustRevision
                let unpaired = service.discoveredPeers.filter { !service.isPinned($0.recipientHandle) }
                if unpaired.isEmpty {
                    Text("No unpaired devices nearby right now.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(unpaired) { peer in
                        Button {
                            verifyPeer = service.stageDiscovered(peer)
                        } label: {
                            HStack {
                                Text(peer.name).foregroundStyle(.primary)
                                Spacer()
                                Text("Verify & pair").font(.subheadline)
                            }
                        }
                    }
                }
            } header: {
                Text("Pair by code with a nearby device")
            } footer: {
                Text("For devices still on RelayPony 3. Both screens show a 6-digit code. A QR code or word code is stronger when the other device has RelayPony 4.")
            }

            Section {
                Button {
                    passPrompt = .export
                } label: {
                    Label("Export identity", systemImage: "square.and.arrow.up")
                }
                Button {
                    importIsAddresses = false
                    showImporter = true
                } label: {
                    Label("Import identity", systemImage: "square.and.arrow.down")
                }
                if !service.identityBackupStatus.isEmpty {
                    Text(service.identityBackupStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Identity backup")
            } footer: {
                Text("Save your keypair and paired devices as a passphrase-protected file to move them to a new device. Importing replaces this device's identity (restart to finish).")
            }

            Section {
                Button {
                    passPrompt = .exportAddresses
                } label: {
                    Label("Export addresses", systemImage: "person.crop.rectangle.stack")
                }
                Button {
                    importIsAddresses = true
                    showImporter = true
                } label: {
                    Label("Import addresses", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("Address book")
            } footer: {
                Text("Back up just your saved devices as a passphrase-protected file. Importing merges them into your address book and never changes your identity.")
            }

            Section {
                TextField("https://relaypony.app", text: $relayURLText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                HStack {
                    Button("Save") { saveRelay() }
                    Spacer()
                    Button("Reset to default") {
                        RelayConfig.resetBaseURL()
                        relayURLText = RelayConfig.baseURL.absoluteString
                        relaySaved = String(localized: "Using default relay", bundle: .language)
                    }
                    .foregroundStyle(.secondary)
                }
                if !relaySaved.isEmpty {
                    Text(relaySaved).font(.caption2).foregroundStyle(.secondary)
                }
                Link(destination: URL(string: "https://relaypony.app/self-host")!) {
                    iconRow("How to self-host", "Run your own relay in a few commands", "server.rack", .indigo)
                }
                Link(destination: URL(string: "https://github.com/norsehorse-dev/RelayPony-Relay")!) {
                    iconRow("Relay server on GitHub", "Open source (Apache-2.0). PHP and MySQL", "chevron.left.forwardslash.chevron.right", .primary)
                }
            } header: {
                Text("Relay server")
            } footer: {
                Text("When two paired devices can't reach each other directly, RelayPony uses a small relay to broker the connection. Only when a direct link can't be made does it pass the transfer through as a fallback. Everything through the relay is end-to-end encrypted, so it only ever sees ciphertext, never your files or keys. Both devices must point at the same relay. Leave the default, or run your own.")
            }
        }
        .navigationTitle("Advanced")
        .sheet(item: $verifyPeer) { peer in
            VerifySheet(peer: peer, service: service) { verifyPeer = nil }
        }
        .alert("New inbox?", isPresented: $confirmRotate) {
            Button("Make a new inbox") {
                service.routing.rotateInbox()
                service.notice = String(localized: "This device has a new inbox.", bundle: .language)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paired devices learn the new inbox the next time you send to them. Until then, sends from them over the internet may not arrive.")
        }
        .alert(
            renameCandidate.map { String(localized: "Rename \($0.name)", bundle: .language) } ?? "",
            isPresented: Binding(get: { renameCandidate != nil }, set: { if !$0 { renameCandidate = nil } }),
            presenting: renameCandidate
        ) { device in
            TextField(service.givenName(device.recipientHandle), text: $renameDraft)
                .textInputAutocapitalization(.words)
            Button("Save") { service.renameDevice(device, to: renameDraft); renameCandidate = nil }
            Button("Cancel", role: .cancel) { renameCandidate = nil }
        } message: { device in
            Text("This name stays on this device. The other device calls itself \(service.givenName(device.recipientHandle)). Leave it empty to use that name.")
        }
        .alert(
            unpairCandidate.map { String(localized: "Unpair \($0.name)?", bundle: .language) } ?? "",
            isPresented: Binding(get: { unpairCandidate != nil }, set: { if !$0 { unpairCandidate = nil } }),
            presenting: unpairCandidate
        ) { device in
            Button("Unpair", role: .destructive) { service.unpair(device); unpairCandidate = nil }
            Button("Cancel", role: .cancel) { unpairCandidate = nil }
        } message: { device in
            Text("This device stops trusting \(device.name), and RelayPony tells \(device.name) to forget this device too. To send to each other again, pair again.")
        }
        .sheet(item: $passPrompt) { prompt in
            let isExport = (prompt == .export || prompt == .exportAddresses)
            PassphraseSheet(
                title: {
                    switch prompt {
                    case .export: return "Export identity"
                    case .importing: return "Import identity"
                    case .exportAddresses: return "Export addresses"
                    case .importAddresses: return "Import addresses"
                    }
                }(),
                requireConfirmation: isExport,
                confirmLabel: isExport ? "Export" : "Import"
            ) { passphrase in
                switch prompt {
                case .export:
                    if let data = service.makeBackup(passphrase: passphrase) {
                        exportDocument = BackupDocument(data: data)
                        exportFilename = "relaypony-identity.age"
                        showExporter = true
                    } else {
                        service.identityBackupStatus = String(localized: "Could not read this device's identity.", bundle: .language)
                    }
                case .importing:
                    if let url = importURL, let data = readSecurityScoped(url) {
                        service.importIdentity(passphrase: passphrase, data: data)
                    } else {
                        service.identityBackupStatus = String(localized: "Could not read that file.", bundle: .language)
                    }
                case .exportAddresses:
                    if let data = service.makeAddressBackup(passphrase: passphrase) {
                        exportDocument = BackupDocument(data: data)
                        exportFilename = "relaypony-addresses.age"
                        showExporter = true
                    } else {
                        service.identityBackupStatus = String(localized: "Could not export addresses.", bundle: .language)
                    }
                case .importAddresses:
                    if let url = importURL, let data = readSecurityScoped(url) {
                        service.importAddresses(passphrase: passphrase, data: data)
                    } else {
                        service.identityBackupStatus = String(localized: "Could not read that file.", bundle: .language)
                    }
                }
            }
        }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .data,
            defaultFilename: exportFilename
        ) { result in
            if case .success = result { service.identityBackupStatus = String(localized: "Identity exported.", bundle: .language) }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case .success(let url) = result {
                importURL = url
                let addresses = importIsAddresses
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { passPrompt = addresses ? .importAddresses : .importing }
            }
        }
    }


    private func saveRelay() {
        let t = relayURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http", u.host != nil else {
            relaySaved = String(localized: "Enter a valid http(s) URL", bundle: .language); return
        }
        RelayConfig.baseURL = u
        relayURLText = u.absoluteString
        relaySaved = String(localized: "Saved", bundle: .language)
    }

    /// A settings row: leading tinted SF Symbol, a primary title, and an optional secondary caption.
    /// Shared by the Help, More-from-NorseHorse, relay and About link rows so they read as one set.
    private func iconRow(_ title: String, _ note: String?, _ systemImage: String, _ tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).foregroundStyle(.primary)
                if let note {
                    Text(LocalizedStringKey(note)).font(.caption).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: systemImage).foregroundStyle(tint)
        }
    }
}

private enum PassPrompt: Identifiable {
    case export
    case importing
    case exportAddresses
    case importAddresses
    var id: Int {
        switch self {
        case .export: return 0
        case .importing: return 1
        case .exportAddresses: return 2
        case .importAddresses: return 3
        }
    }
}

private func readSecurityScoped(_ url: URL) -> Data? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    return try? Data(contentsOf: url)
}

private struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct PassphraseSheet: View {
    let title: String
    let requireConfirmation: Bool
    let confirmLabel: String
    let onSubmit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmation = ""

    private var mismatch: Bool { requireConfirmation && !confirmation.isEmpty && passphrase != confirmation }
    private var canSubmit: Bool { !passphrase.isEmpty && (!requireConfirmation || passphrase == confirmation) }
    private var footerText: String {
        requireConfirmation
            ? String(localized: "You'll need this passphrase to import on the other device. There's no recovery if you forget it.", bundle: .language)
            : String(localized: "Enter the passphrase this backup was exported with.", bundle: .language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(LocalizedStringKey(title)).font(.headline)
            SecureField("Passphrase", text: $passphrase).textFieldStyle(.roundedBorder)
            if requireConfirmation {
                SecureField("Confirm passphrase", text: $confirmation).textFieldStyle(.roundedBorder)
            }
            if mismatch {
                Text("Passphrases don't match.").font(.caption).foregroundStyle(.red)
            }
            Text(footerText).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(LocalizedStringKey(confirmLabel)) {
                    let entered = passphrase
                    dismiss()
                    onSubmit(entered)
                }
                .disabled(!canSubmit)
            }
            .padding(.top, 8)
        }
        .padding()
    }
}

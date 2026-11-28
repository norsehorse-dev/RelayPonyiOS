//
//  SendFlow.swift
//  RelayPony
//
//  The 4.0 send flow (plan sections 4.3, 4.4 and 8.1): the Send-to sheet, where a tap on a paired
//  device sends to it (nearby ones over the LAN, the rest over the internet, with no choice to
//  make), and the transfer screen with each device's route, progress and Stop. The older 6-digit
//  verify sheet stays here for Advanced. Mirrors the Android SendToSheet and TransferProgressScreen.
//

import SwiftUI
import RelayPonyKit

// MARK: - Model

/// How a send to one device is travelling.
enum SendRoute: Equatable {
    case nearby, internet, internetDirect, internetRelay
}

enum LegState: Equatable {
    case connecting, sending, sent, failed, cancelled
}

/// One device's part of a send.
struct SendLeg: Identifiable, Equatable {
    let handle: String
    let name: String
    var route: SendRoute
    var state: LegState
    /// 0...1, or nil while it can't be known yet.
    var progress: Double?
    var error: String?
    /// The device answered but doesn't have this one paired (PROTOCOL_v3 section 9.3).
    var refused = false
    var id: String { handle }
    var active: Bool { state == .connecting || state == .sending }
}

/// What the transfer screen shows: the files, and each device they are going to.
struct OutgoingBatch: Equatable {
    let fileNames: [String]
    let totalBytes: Int64
    var legs: [SendLeg]
    var active: Bool { legs.contains { $0.active } }
    var allSent: Bool { legs.allSatisfy { $0.state == .sent } }
}

/// A paired device as the Send-to sheet lists it.
struct SendTarget: Identifiable, Equatable {
    let handle: String
    let name: String
    let nearby: Bool
    var id: String { handle }
}

/// A file picked or shared in, waiting to be sent.
struct StagedFile: Identifiable, Equatable {
    let url: URL
    let name: String
    let size: Int64
    var id: URL { url }
}

// MARK: - Send-to sheet

struct SendToSheet: View {
    @ObservedObject var service: TransferService
    @State private var selected: Set<String> = []
    /// Plan section 10: on Wi-Fi a while with paired devices but none seen nearby, the network may
    /// be keeping devices apart (client isolation).
    @State private var lookedAWhile = false
    @State private var query = ""

    var body: some View {
        let _ = service.trustRevision
        let targets = service.sendTargets
        let searchable = targets.count >= DeviceSearch.minimumCount
        // Ticked devices stay ticked while filtered out; the Send button still counts them.
        let shown = searchable ? targets.filter {
            DeviceSearch.matches(query, fields: [$0.name, service.givenName($0.handle)])
        } : targets
        NavigationStack {
            List {
                Section {
                    ForEach(service.staged.prefix(3)) { f in
                        Text(f.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    }
                    if service.staged.count > 3 {
                        Text("and \(service.staged.count - 3) more").font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Send \(service.staged.count) file(s) (\(service.stagedBytesLabel)) to")
                }

                Section {
                    // The hint ends "sending over the internet still works", untrue in local network only.
                    if !service.lanOnly, lookedAWhile, service.wifiAvailable, !targets.isEmpty, !targets.contains(where: { $0.nearby }) {
                        Text("No paired devices found on this Wi-Fi. If they're here, the network may keep devices apart. Sending over the internet still works.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if targets.isEmpty {
                        Text("No paired devices yet. Pair one to send to it.")
                            .foregroundStyle(.secondary)
                    }
                    if searchable, shown.isEmpty {
                        Text("No device matches \"\(query.trimmingCharacters(in: .whitespaces))\".")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(shown) { target in
                        row(target)
                    }
                    Button {
                        service.sendToOpen = false
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            service.pair.open(.scan, sendAfter: true)
                        }
                    } label: {
                        Label("Pair a new device", systemImage: "qrcode")
                    }
                } footer: {
                    if !targets.isEmpty {
                        Text("Tap a device to send, or tick several.")
                    }
                }
            }
            .navigationTitle("Send to")
            .navigationBarTitleDisplayMode(.inline)
            .deviceSearch($query, enabled: searchable)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { service.sendToOpen = false }
                }
                if !selected.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send (\(selected.count))") { service.sendToDevices(Array(selected)) }
                    }
                }
            }
        }
        .onAppear { selected = service.sendToPreselect }
        .task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            lookedAWhile = true
        }
    }

    private func row(_ t: SendTarget) -> some View {
        let ticked = selected.contains(t.handle)
        return HStack(spacing: 12) {
            Button {
                if ticked { selected.remove(t.handle) } else { selected.insert(t.handle) }
            } label: {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(ticked ? Brand.violet : Color.secondary)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(LocalizedStringKey(t.nearby ? "Nearby" : (service.lanOnly ? "Not on this network" : "Over the internet")))
                    .font(.caption)
                    .foregroundStyle(t.nearby ? Brand.cyan : Color.secondary)
            }
            Spacer()
            if selected.isEmpty {
                Image(systemName: t.nearby ? "wifi" : "globe").foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            // A plain tap sends; once boxes are ticked, taps add to the selection.
            if selected.isEmpty {
                service.sendToDevices([t.handle])
            } else if ticked {
                selected.remove(t.handle)
            } else {
                selected.insert(t.handle)
            }
        }
    }
}

private extension View {
    /// The search field for a long device list, always showing so it doesn't need a pull to find.
    @ViewBuilder
    func deviceSearch(_ query: Binding<String>, enabled: Bool) -> some View {
        if enabled {
            searchable(text: query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search devices"))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } else {
            self
        }
    }
}

// MARK: - Transfer screen

struct TransferProgressView: View {
    @ObservedObject var service: TransferService

    var body: some View {
        NavigationStack {
            ScrollView {
                if let batch = service.batch {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(batch.fileNames.count) file(s) · \(ByteCountFormatter.string(fromByteCount: batch.totalBytes, countStyle: .file))")
                                .font(.headline)
                            ForEach(Array(batch.fileNames.prefix(5).enumerated()), id: \.offset) { _, name in
                                Text("• \(name)").font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            if batch.fileNames.count > 5 {
                                Text("and \(batch.fileNames.count - 5) more").font(.footnote).foregroundStyle(.secondary)
                            }
                        }

                        ForEach(batch.legs) { leg in legCard(leg) }

                        if batch.active {
                            Button(role: .destructive) {
                                service.stopSending()
                            } label: {
                                Text("Stop").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            Button("Keep sending in the background") { service.transferVisible = false }
                                .frame(maxWidth: .infinity)
                        } else {
                            Button {
                                service.closeTransfer()
                            } label: {
                                Text("Done")
                            }
                            .buttonStyle(GradientButtonStyle())
                            Button {
                                service.sendMore()
                            } label: {
                                Text(batch.legs.count == 1
                                     ? String(localized: "Send more to \(batch.legs[0].name)", bundle: .language)
                                     : String(localized: "Send more to the same devices", bundle: .language))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding()
                }
            }
            // Opaque, so the Send screen underneath never shows through the cover.
            .background(Color(.systemBackground).ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: service.batch?.allSent ?? false) { _, sent in
            if sent { Haptics.success() }
        }
    }

    private var title: String {
        guard let batch = service.batch else { return "" }
        if batch.active { return String(localized: "Sending", bundle: .language) }
        return batch.allSent ? String(localized: "Sent", bundle: .language) : String(localized: "Finished", bundle: .language)
    }

    private func legCard(_ leg: SendLeg) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(leg.name).font(.headline).lineLimit(1)
                Spacer()
                Text(stateLabel(leg))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(leg.state == .sent ? Brand.cyan : leg.state == .failed ? Color.red : Color.secondary)
                    .monospacedDigit()
            }
            Text(routeLabel(leg.route)).font(.footnote).foregroundStyle(.secondary)
            if leg.active {
                if let p = leg.progress {
                    ProgressView(value: p).tint(Brand.violet)
                } else {
                    ProgressView().progressViewStyle(.linear).tint(Brand.violet)
                }
            }
            if leg.state == .failed && leg.refused {
                // It answered, but doesn't have this device paired (PROTOCOL_v3 section 9.3).
                Text("\(leg.name) doesn't have this device paired. Pair the two again, then try again.")
                    .font(.footnote)
                HStack(spacing: 20) {
                    Button("Pair") {
                        service.transferVisible = false
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 600_000_000)
                            service.pair.open(.qr)
                        }
                    }
                    Button("Try again") { service.retryLeg(leg.handle) }
                }
                .font(.footnote.weight(.semibold))
            } else if leg.state == .failed {
                Text("Make sure RelayPony is open on \(leg.name), then try again.")
                    .font(.footnote)
                if leg.route != .nearby {
                    Text("If it still fails, check your connection, or the relay server in Advanced.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let error = leg.error, !error.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Button("Try again") { service.retryLeg(leg.handle) }
                    .font(.footnote.weight(.semibold))
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func stateLabel(_ leg: SendLeg) -> String {
        switch leg.state {
        case .connecting: return String(localized: "Connecting…", bundle: .language)
        case .sending:
            if let p = leg.progress { return "\(Int(p * 100))%" }
            return String(localized: "Sending…", bundle: .language)
        case .sent: return String(localized: "Sent", bundle: .language)
        case .failed: return String(localized: "Not sent", bundle: .language)
        case .cancelled: return String(localized: "Stopped", bundle: .language)
        }
    }

    private func routeLabel(_ route: SendRoute) -> String {
        switch route {
        case .nearby: return String(localized: "Nearby, direct", bundle: .language)
        case .internet: return String(localized: "Over the internet", bundle: .language)
        case .internetDirect: return String(localized: "Over the internet, direct", bundle: .language)
        case .internetRelay: return String(localized: "Over the internet, via relay", bundle: .language)
        }
    }
}

/// The review-and-confirm step for a device, shown after a discovery tap or a scan. It surfaces the
/// name, the six-digit verification code derived from both handles, and the full handle. The code is
/// the same on both devices, so it becomes a true mutual check once the other side shows it too.
struct VerifySheet: View {
    let peer: TransferService.ScannedPeer
    @ObservedObject var service: TransferService
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer().frame(height: 8)
            Text("Pair with \(peer.name)")
                .font(.title2.bold())
                .multilineTextAlignment(.center)

            VStack(spacing: 6) {
                Text("Verification code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(peer.sas)
                    .font(.system(size: 46, weight: .bold, design: .monospaced))
                    .foregroundStyle(Brand.violet)
                Text("If \(peer.name) shows this same code, the connection is verified.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Text(peer.handle)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.horizontal)

            Spacer()

            Button {
                service.confirmPairing(peer)
                onDone()
            } label: {
                Label("Pair this device", systemImage: "checkmark.shield.fill")
            }
            .buttonStyle(GradientButtonStyle())

            Button(role: .cancel) {
                service.pairStatus = ""
                onDone()
            } label: {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .presentationDetents([.medium, .large])
    }
}

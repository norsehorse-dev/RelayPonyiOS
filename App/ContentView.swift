//
//  ContentView.swift
//  RelayPony
//
//  Root of the app (plan section 4.1): two tabs, Send and Received, with the pair icon and Settings
//  in the top bar of each. Receiving runs whenever the app is in front, so there is no Receive tab.
//  The Send-to sheet, the pair sheet and the transfer screen are presented from here. The whole app
//  is tinted with the brand violet so links, toggles, and selection read as part of the identity.
//

import SwiftUI
import RelayPonyKit

struct ContentView: View {
    @ObservedObject var model: IdentityModel
    @ObservedObject var transfer: TransferService
    @ObservedObject var pair: PairingModel
    @AppStorage("selectedTab4") private var selectedTab = 0
    @State private var showSettings = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                HomeView(service: transfer)
                    .toolbar { topButtons }
            }
            .tabItem { Label("Send", systemImage: "paperplane.fill") }
            .tag(0)

            NavigationStack {
                FilesView(service: transfer)
                    .toolbar { topButtons }
            }
            .tabItem { Label("Received", systemImage: "tray.full.fill") }
            .tag(1)
        }
        .tint(Brand.violet)
        .modifier(PairPromptsModifier(
            pair: pair,
            active: !pair.sheetOpen && !transfer.sendToOpen && !transfer.transferVisible && !showSettings
        ))
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView(model: model, service: transfer)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $transfer.sendToOpen) {
            SendToSheet(service: transfer)
        }
        .sheet(isPresented: $pair.sheetOpen, onDismiss: { pair.close() }) {
            PairSheet(pair: pair, service: transfer)
        }
        .fullScreenCover(isPresented: Binding(
            get: { transfer.transferVisible && transfer.batch != nil },
            set: { transfer.transferVisible = $0 }
        )) {
            TransferProgressView(service: transfer)
                .presentationBackground(Color(.systemBackground))
        }
        .overlay(alignment: .bottom) {
            if let notice = transfer.notice {
                Text(notice)
                    .font(.footnote)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 64)
                    .padding(.horizontal)
                    .onTapGesture { transfer.notice = nil }
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: transfer.notice)
        .task(id: transfer.notice) {
            guard transfer.notice != nil else { return }
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            transfer.notice = nil
        }
        .onChange(of: scenePhase) { _, phase in
            transfer.setForeground(phase != .background)
            if phase == .active { transfer.takeSharedItems() }
        }
        .onAppear {
            transfer.setForeground(scenePhase != .background)
            transfer.takeSharedItems()
        }
        .task {
            // Store-screenshot demo mode: after listening and browsing have started, so they do
            // not replace what the demo puts up. Nothing happens outside a demo launch.
            guard Demo.active else { return }
            try? await Task.sleep(nanoseconds: 700_000_000)
            Demo.apply(transfer, pair: pair)
        }
        .onOpenURL { url in
            // relaypony://send from the share extension (plan section 17).
            guard url.scheme == ShareHandoff.urlScheme else { return }
            showSettings = false
            transfer.takeSharedItems()
        }
    }

    @ToolbarContentBuilder
    private var topButtons: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            HStack(spacing: 16) {
                Button {
                    pair.open()
                } label: {
                    Image(systemName: "qrcode")
                }
                .accessibilityLabel("Pair a device")
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
        }
    }
}

#Preview {
    ContentView(model: IdentityModel(), transfer: TransferService(), pair: PairingModel())
}

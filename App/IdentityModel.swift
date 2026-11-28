//
//  IdentityModel.swift
//  RelayPony
//
//  App-level glue: loads this device's identity from the Keychain on launch (generating it the
//  first time), opens the persistent trust store, and publishes what the UI shows. The testable
//  logic lives in RelayPonyKit; this is the thin device-facing layer over it.
//
//  Phase 17: the keychain store here carries the same shared access group as TransferService.
//  This matters on a fresh install: if the two loaders used different keychain scopes, each
//  could generate its own identity and Settings would display a public key the network never
//  advertises. Same group, same item, one identity. (The vestigial trust-store list below is
//  unreferenced since phase 7 and deliberately left alone; it reads a file nothing writes.)
//

import SwiftUI
import Combine
import RelayPonyKit

@MainActor
final class IdentityModel: ObservableObject {

    @Published var recipientHandle: String = ""
    @Published var pinnedDevices: [PinnedDevice] = []
    @Published var errorMessage: String?

    private let trustStore: TrustStore?

    init() {
        do {
            let store = KeychainIdentityStore(accessGroup: SharedContainer.keychainAccessGroup)
            let loaded = try DeviceIdentity.loadOrCreate(store: store)
            let trust = try FileTrustStore(fileURL: try FileTrustStore.defaultURL())
            self.trustStore = trust
            self.recipientHandle = loaded.recipientHandle
            self.pinnedDevices = trust.all()
        } catch {
            self.trustStore = nil
            self.errorMessage = "Could not load identity: \(error)"
        }
    }

    func unpin(_ device: PinnedDevice) {
        guard let trustStore else { return }
        try? trustStore.remove(device.recipientHandle)
        pinnedDevices = trustStore.all()
    }
}

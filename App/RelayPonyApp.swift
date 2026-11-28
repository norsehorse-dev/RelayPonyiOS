//
//  RelayPonyApp.swift
//  RelayPony
//

import SwiftUI

@main
struct RelayPonyApp: App {
    @StateObject private var identity = IdentityModel()
    @StateObject private var transfer = TransferService()
    @StateObject private var i18n = LocalizationManager()
    @AppStorage("onboardingCompleted") private var onboardingCompleted = false

    init() {
        // Store-screenshot demo mode (debug builds only; empty in release). Seeds its state before
        // the state objects above are first used.
        Demo.prepare()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if onboardingCompleted {
                    ContentView(model: identity, transfer: transfer, pair: transfer.pair)
                } else {
                    OnboardingView(service: transfer) { onboardingCompleted = true }
                }
            }
            .environmentObject(i18n)
            .environment(\.locale, i18n.locale)
            .id(i18n.effectiveCode)
        }
    }
}

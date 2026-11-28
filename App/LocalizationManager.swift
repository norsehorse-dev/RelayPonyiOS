//
//  LocalizationManager.swift
//  RelayPony
//
//  Holds the language choice ("system" or a specific code), persists it, and applies it live by
//  reclassing the bundle. "System" maps to the device's preferred language, snapped to the nearest
//  one RelayPony ships. The root view applies .environment(\.locale, ...) for number and date
//  formatting and .id(effectiveCode) so the whole tree re-renders the instant the language changes,
//  with no relaunch. Matches the Pony-family pattern.
//

import SwiftUI
import Combine

final class LocalizationManager: ObservableObject {

    /// The languages RelayPony ships, matching the .lproj folders in the bundle.
    static let supported = ["en", "es", "de", "fr", "ja", "hi", "pt-BR"]

    /// "system" or one of the supported codes.
    @Published var selection: String {
        didSet {
            UserDefaults.standard.set(selection, forKey: "appLanguage")
            apply()
        }
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: "appLanguage") ?? "system"
        selection = saved
        apply()
    }

    /// The code actually in effect: the explicit choice, or the device language snapped to the
    /// nearest supported one when "system".
    var effectiveCode: String {
        selection == "system" ? Self.nearestSupported() : selection
    }

    var locale: Locale { Locale(identifier: effectiveCode) }

    private func apply() {
        Bundle.setLanguage(effectiveCode)
    }

    static func nearestSupported() -> String {
        for preferred in Locale.preferredLanguages {
            let code = preferred.lowercased()
            if code.hasPrefix("pt") { return "pt-BR" }
            for candidate in supported where candidate != "pt-BR" {
                if code.hasPrefix(candidate) { return candidate }
            }
        }
        return "en"
    }

    /// Each language shown in its own name, which is the convention for language pickers. "System"
    /// is localized to the current language.
    static func displayName(_ value: String) -> String {
        switch value {
        case "system": return String(localized: "System Default", bundle: .language)
        case "en": return "English"
        case "es": return "Español"
        case "de": return "Deutsch"
        case "fr": return "Français"
        case "ja": return "日本語"
        case "hi": return "हिन्दी"
        case "pt-BR": return "Português (BR)"
        default: return value
        }
    }
}

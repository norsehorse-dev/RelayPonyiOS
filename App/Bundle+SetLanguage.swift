//
//  Bundle+SetLanguage.swift
//  RelayPony
//
//  Lets the app override the localization bundle at runtime so the in-app language picker takes
//  effect immediately, not only after a relaunch. Bundle.main is reclassed to LocalizedBundle, which
//  redirects localized string lookups to the chosen .lproj. Combined with re-rendering the view tree
//  (see RelayPonyApp's .id), this switches language live. Text("literal") goes through
//  localizedString(forKey:value:table:) and so follows the override. String(localized:) does NOT:
//  it resolves its LocalizedStringResource without calling that method, so every String(localized:)
//  in the app passes `bundle: .language` explicitly (see Bundle.language below). Matches the approach
//  used across the Pony family.
//

import Foundation
import ObjectiveC

private var associatedLanguageBundleKey: UInt8 = 0

final class LocalizedBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if let override = objc_getAssociatedObject(self, &associatedLanguageBundleKey) as? Bundle {
            return override.localizedString(forKey: key, value: value, table: tableName)
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}

extension Bundle {
    /// The bundle String(localized:) must read from: the chosen language's .lproj while an in-app
    /// override is active, otherwise the main bundle. Text("literal") needs no such help.
    static var language: Bundle {
        (objc_getAssociatedObject(Bundle.main, &associatedLanguageBundleKey) as? Bundle) ?? Bundle.main
    }

    static func setLanguage(_ language: String) {
        object_setClass(Bundle.main, LocalizedBundle.self)

        let override: Bundle?
        if let path = Bundle.main.path(forResource: language, ofType: "lproj") {
            override = Bundle(path: path)
        } else {
            override = nil
        }
        objc_setAssociatedObject(
            Bundle.main,
            &associatedLanguageBundleKey,
            override,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }
}

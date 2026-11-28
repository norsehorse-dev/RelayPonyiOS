//
//  SharedContainer.swift
//  RelayPonyKit
//
//  Phase 17 groundwork for the share extension: the one place that decides where the shared
//  state lives, so the app and (soon) the extension read the same trust store and the same
//  keychain item. The phase 7 lesson — two stores quietly pointing at two files — is enforced
//  structurally here: nobody else constructs these URLs.
//
//  The App Group must be added in Xcode (Signing & Capabilities → App Groups) with exactly the
//  identifier below, on the app target now and the extension target when it exists. Until the
//  capability is present, `containerURL` returns nil and everything falls back to the original
//  per-app locations, so a build without the entitlement behaves exactly like phase 14.
//

import Foundation

public enum SharedContainer {

    /// The App Group identifier. If a different one is chosen in the Apple Developer portal,
    /// change it here and nowhere else.
    public static let appGroupID = "group.com.relaypony.app"

    /// The keychain access group for the device identity. An App Group identifier is valid as a
    /// keychain access group on iOS, which is why no separate Keychain Sharing capability is
    /// needed: the same group shares both the file container and the keychain item.
    public static let keychainAccessGroup = appGroupID

    /// The shared trust-store URL, or nil when the App Group capability is not configured.
    public static func trustStoreURL(
        fileManager: FileManager = .default,
        groupID: String = appGroupID
    ) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("trust.json")
    }

    /// Pick the store to use, migrating on first sight of the shared container: if `shared` is
    /// available but does not exist yet and `legacy` does, the legacy file is copied over —
    /// copied, not moved, so the original stays behind as a backup. An existing shared file is
    /// never overwritten. With no shared container (`shared == nil`), the legacy URL is returned
    /// and nothing changes.
    public static func migrateIfNeeded(
        legacy: URL,
        shared: URL?,
        fileManager: FileManager = .default
    ) -> URL {
        guard let shared else { return legacy }
        if !fileManager.fileExists(atPath: shared.path),
           fileManager.fileExists(atPath: legacy.path) {
            try? fileManager.copyItem(at: legacy, to: shared)
        }
        return shared
    }
}

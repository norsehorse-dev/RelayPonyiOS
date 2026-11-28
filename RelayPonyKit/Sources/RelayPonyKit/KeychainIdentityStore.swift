//
//  KeychainIdentityStore.swift
//  RelayPonyKit
//
//  IdentityStore backed by the iOS/macOS Keychain. The age secret key is stored as a generic
//  password item, encrypted at rest by the system keychain, scoped to this device only (it must
//  not migrate to another device, since each device has its own identity). This replaces the
//  Android approach of wrapping the secret with a Keystore AES key and stashing the ciphertext in
//  preferences; the Keychain provides the at-rest encryption directly.
//
//  Phase 17: the store can now place the item in a keychain access group (the App Group, see
//  SharedContainer), so the share extension can read the same identity. The rules are written to
//  make this impossible to brick:
//
//    - Reads prefer the grouped item, then fall back to the original ungrouped item. The first
//      time the ungrouped secret is seen while a group is configured, a copy is added to the
//      group (the original stays behind as a backup, mirroring the trust-store migration).
//    - Writes try the group first and fall back to the ungrouped item, which is exactly the
//      pre-phase-17 behavior. A build without the App Group entitlement therefore works
//      unchanged — grouped calls fail (errSecMissingEntitlement) and the fallback carries on.
//
//  Not exercised by `swift test` (keychain access from a terminal test process is unreliable); the
//  identity lifecycle is tested against InMemoryIdentityStore, and this thin wrapper is verified on
//  device and in the simulator.
//

import Foundation
import Security

public enum KeychainError: Error, Equatable {
    case unexpectedStatus(OSStatus)
    case dataEncodingFailed
}

public final class KeychainIdentityStore: IdentityStore {

    private let service: String
    private let account: String
    private let accessGroup: String?

    public init(
        service: String = "com.relaypony.app",
        account: String = "device-age-identity",
        accessGroup: String? = nil
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }

    public func loadSecret() throws -> String? {
        if accessGroup != nil {
            switch read(grouped: true) {
            case .found(let secret):
                return secret
            case .missing, .unavailable:
                // Not migrated yet, or the entitlement is absent: fall back to the original item.
                break
            }
        }
        switch read(grouped: false) {
        case .found(let secret):
            if accessGroup != nil { migrateToGroup(secret) }
            return secret
        case .missing:
            return nil
        case .unavailable(let status):
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func saveSecret(_ secret: String) throws {
        guard let data = secret.data(using: .utf8) else { throw KeychainError.dataEncodingFailed }
        if accessGroup != nil, upsert(data, grouped: true) == errSecSuccess {
            return
        }
        // No group configured, or the grouped write failed (e.g. entitlement not added yet):
        // behave exactly as before phase 17.
        let status = upsert(data, grouped: false)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    public func clear() throws {
        var worst: OSStatus = errSecSuccess
        for grouped in [true, false] {
            if grouped && accessGroup == nil { continue }
            let status = SecItemDelete(matchQuery(grouped: grouped) as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && status != errSecMissingEntitlement {
                worst = status
            }
        }
        guard worst == errSecSuccess else { throw KeychainError.unexpectedStatus(worst) }
    }

    // MARK: - Internals

    private enum ReadResult {
        case found(String)
        case missing
        case unavailable(OSStatus)
    }

    private func matchQuery(grouped: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if grouped, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func read(grouped: Bool) -> ReadResult {
        var query = matchQuery(grouped: grouped)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let secret = String(data: data, encoding: .utf8) else {
                return .unavailable(errSecDecode)
            }
            return .found(secret)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable(status)
        }
    }

    /// Update the item, adding it if it does not exist. Returns the final status.
    private func upsert(_ data: Data, grouped: Bool) -> OSStatus {
        let match = matchQuery(grouped: grouped)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        if updateStatus == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(add as CFDictionary, nil)
        }
        return updateStatus
    }

    /// Best-effort copy of the legacy secret into the access group. The legacy item is left in
    /// place as a backup; a duplicate-item result just means a previous migration already ran.
    private func migrateToGroup(_ secret: String) {
        guard let data = secret.data(using: .utf8) else { return }
        var add = matchQuery(grouped: true)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(add as CFDictionary, nil)
    }
}

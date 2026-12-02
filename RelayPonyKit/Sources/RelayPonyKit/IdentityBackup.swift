//
//  IdentityBackup.swift
//  RelayPonyKit
//
//  D5 — identity export / import. Bundles this device's age keypair plus its paired-devices list
//  into a single passphrase-protected file so a new device can take over your identity: because the
//  age HANDLE travels with the secret key, peers who already pinned you stay valid.
//
//  The file is a real, spec-compliant age file wrapped with age's scrypt (passphrase) recipient,
//  written at work factor 16 since 5.0 (64 MiB; 4.x wrote 18, which is 256 MiB and more than an
//  Android app's heap) — identical to the Kotlin RelayPony's `IdentityBackup`, over the same JSON
//  envelope (field names and all). A backup written on Android or desktop imports here and vice
//  versa. This talks to AgePonyCore directly rather than through the transport's channel-trust
//  path, which deliberately has no passphrase mode; a backup is a local, at-rest concern.
//

import Foundation
import AgePonyCore

public enum IdentityBackup {

    /// Format 2 (5.0) adds the post-quantum identity and each pair's key exchange state
    /// (PROTOCOL_v4.md section 8). Every field added since format 1 is optional and readers ignore
    /// fields they don't know, so backups move between 4.x and 5.0 in both directions.
    public static let formatVersion = 2
    /// The addresses-only export has not changed since 4.0 and stays at 1.
    public static let addressFormatVersion = 1
    /// The scrypt work factor backups are written with. Reading accepts whatever the file names.
    public static let scryptWorkFactor = 16

    /// Versioned JSON envelope. Keys match the Kotlin `IdentityBackup.Envelope` exactly so the two
    /// are wire-compatible. `version` is optional on read so a file that omits it still decodes.
    private struct Envelope: Codable {
        var version: Int?
        let identity: String
        let devices: [Dev]
        /// 4.0: this device's private relay inbox, so a restore keeps the inbox paired devices
        /// already post to. Optional; older backups and older readers ignore it.
        var inboxId: String? = nil
        /// 5.0: this device's post-quantum identity, AGE-SECRET-KEY-PQ-1… Optional, as above.
        var pqIdentity: String? = nil
    }

    private struct Dev: Codable {
        let handle: String
        let name: String
        let pinnedAtEpochMs: Int64
        /// 4.0: where to reach this paired device on the relay. Optional, as above.
        var inboxId: String? = nil
        var relay: String? = nil
        /// 5.0: this pair's post-quantum key exchange state (a `PqPeer` line). Optional, as above.
        var pq: String? = nil
    }

    /// The decoded contents of a backup, ready for a controller to apply.
    public struct Imported {
        public let identitySecret: String
        public let devices: [PinnedDevice]
        public var inboxId: String? = nil
        public var routes: [String: PeerRoute] = [:]
        /// 5.0: the post-quantum identity, or nil when the backup has none or it doesn't parse.
        public var pqIdentitySecret: String? = nil
        /// 5.0: each paired device's post-quantum state, as `PqPeer` lines.
        public var pqPeers: [String: String] = [:]
    }

    public enum BackupError: Error, Equatable {
        case wrongPassphrase
        case unreadable
    }

    /// Serialize {identity, devices} to JSON and scrypt-encrypt it to `passphrase`. Returns the
    /// `.age` bytes ready to write to a file.
    public static func export(passphrase: String, identitySecret: String, devices: [PinnedDevice],
                              inboxId: String? = nil, routes: [String: PeerRoute] = [:],
                              pqIdentitySecret: String? = nil, pqPeers: [String: String] = [:]) throws -> Data {
        let envelope = Envelope(
            version: formatVersion,
            identity: identitySecret,
            devices: devices.map {
                let r = routes[$0.recipientHandle]
                return Dev(handle: $0.recipientHandle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs,
                           inboxId: r?.inboxId, relay: r?.relay, pq: pqPeers[$0.recipientHandle])
            },
            inboxId: inboxId,
            pqIdentity: pqIdentitySecret
        )
        let json = try JSONEncoder().encode(envelope)
        return try Age.encrypt(plaintext: json, passphrase: passphrase, workFactor: scryptWorkFactor)
    }

    /// Addresses-only envelope: the paired-devices list with no identity secret. `kind` marks it so
    /// an address file is never mistaken for an identity backup.
    private struct AddressEnvelope: Codable {
        var version: Int?
        let kind: String
        let devices: [Dev]
    }

    /// Export ONLY the paired devices (address book), scrypt-encrypted. No identity secret is included,
    /// so importing it elsewhere merges contacts without touching that device's identity.
    public static func exportAddresses(passphrase: String, devices: [PinnedDevice]) throws -> Data {
        let env = AddressEnvelope(
            version: addressFormatVersion, kind: "addresses",
            devices: devices.map { Dev(handle: $0.recipientHandle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs) }
        )
        let json = try JSONEncoder().encode(env)
        return try Age.encrypt(plaintext: json, passphrase: passphrase, workFactor: scryptWorkFactor)
    }

    /// Decrypt an addresses backup and return its devices to MERGE into the trust store. Also accepts
    /// a full identity backup, extracting just its devices (the identity secret is ignored).
    public static func importAddresses(passphrase: String, data: Data) throws -> [PinnedDevice] {
        let plaintext: Data
        do {
            plaintext = try Age.decrypt(ciphertext: data, passphrase: passphrase)
        } catch AgeError.wrongPassphrase {
            throw BackupError.wrongPassphrase
        } catch {
            throw BackupError.unreadable
        }
        if let env = try? JSONDecoder().decode(AddressEnvelope.self, from: plaintext), env.kind == "addresses" {
            return env.devices.map { PinnedDevice(recipientHandle: $0.handle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs) }
        }
        if let env = try? JSONDecoder().decode(Envelope.self, from: plaintext) {
            return env.devices.map { PinnedDevice(recipientHandle: $0.handle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs) }
        }
        throw BackupError.unreadable
    }

    /// Decrypt a scrypt `.age` backup with `passphrase` and parse the envelope. Throws
    /// `BackupError.wrongPassphrase` on a bad passphrase, `.unreadable` on a non-backup file.
    public static func importBackup(passphrase: String, data: Data) throws -> Imported {
        let plaintext: Data
        do {
            plaintext = try Age.decrypt(ciphertext: data, passphrase: passphrase)
        } catch AgeError.wrongPassphrase {
            throw BackupError.wrongPassphrase
        } catch {
            throw BackupError.unreadable
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: plaintext) else {
            throw BackupError.unreadable
        }
        var routes: [String: PeerRoute] = [:]
        var pqPeers: [String: String] = [:]
        for d in envelope.devices {
            if let id = d.inboxId, InboxIds.isValid(id) { routes[d.handle] = PeerRoute(inboxId: id, relay: d.relay ?? "") }
            if let line = d.pq, PqPeer.decode(line) != nil { pqPeers[d.handle] = line }
        }
        var pqSecret: String?
        if let s = envelope.pqIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           (try? PqIdentity(secretString: s)) != nil {
            pqSecret = s
        }
        return Imported(
            identitySecret: envelope.identity,
            devices: envelope.devices.map {
                PinnedDevice(recipientHandle: $0.handle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs)
            },
            inboxId: envelope.inboxId.flatMap { InboxIds.isValid($0) ? $0 : nil },
            routes: routes,
            pqIdentitySecret: pqSecret,
            pqPeers: pqPeers
        )
    }
}

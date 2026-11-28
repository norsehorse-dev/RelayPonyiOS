//
//  FileTrustStore.swift
//  RelayPonyKit
//
//  Persistent TrustStore backed by a JSON file in the app container, the iOS analog of the
//  Android SharedPreferences-backed store. Stores only public handles and display names; app
//  sandboxing provides the confidentiality these public values need. Each mutation rewrites the
//  file atomically (last write wins).
//
//  A device can also carry a nickname the user chose here (4.1). It is saved beside the pin,
//  never leaves this device, and wins over the name the device gave for every label. `pin` only
//  ever replaces the given name, so pairing again or an inbox announcement can't undo a rename.
//

import Foundation

public final class FileTrustStore: TrustStore {

    private let url: URL
    private var byHandle: [String: PinnedDevice] = [:]
    private var order: [String] = []
    private var nicknames: [String: String] = [:]

    /// The longest name kept for a device: long enough for a real name, short enough to keep the
    /// pairing QR small. Matches Android's MAX_DEVICE_NAME.
    public static let maxNameLength = 32

    /// One entry of the JSON file. Files written before 4.1 have no `nickname` and decode as nil.
    private struct Record: Codable {
        let recipientHandle: String
        let name: String
        let pinnedAtEpochMs: Int64
        let nickname: String?
    }

    public init(fileURL: URL) throws {
        self.url = fileURL
        try load()
    }

    /// Default location: <ApplicationSupport>/relaypony_trust.json, creating the directory if
    /// needed. On device this is inside the app's private container.
    public static func defaultURL() throws -> URL {
        let dir = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return dir.appendingPathComponent("relaypony_trust.json")
    }

    public func pin(handle: String, name: String, nowMs: Int64) throws {
        guard !handle.isEmpty else { throw TrustStoreError.emptyHandle }
        if byHandle[handle] == nil { order.append(handle) }
        byHandle[handle] = PinnedDevice(recipientHandle: handle, name: name, pinnedAtEpochMs: nowMs)
        try persist()
    }

    public func isPinned(_ handle: String) -> Bool { byHandle[handle] != nil }

    public func get(_ handle: String) -> PinnedDevice? { byHandle[handle].map(shown) }

    public func all() -> [PinnedDevice] { order.compactMap { byHandle[$0].map(shown) } }

    public func remove(_ handle: String) throws {
        byHandle[handle] = nil
        nicknames[handle] = nil
        order.removeAll { $0 == handle }
        try persist()
    }

    // MARK: - Nicknames

    /// The nickname the user gave `handle` on this device, or nil when it has none.
    public func nickname(_ handle: String) -> String? { nicknames[handle] }

    /// The name the device gave for itself when it paired, whatever it is called here.
    public func givenName(_ handle: String) -> String? { byHandle[handle]?.name }

    /// Set or, with a blank `nickname`, clear the local name for a paired device. A nickname equal
    /// to the given name is stored as none.
    public func rename(_ handle: String, nickname: String) throws {
        guard let device = byHandle[handle] else { return }
        let clean = FileTrustStore.cleanName(nickname)
        nicknames[handle] = (clean.isEmpty || clean == device.name) ? nil : clean
        try persist()
    }

    /// One line, no control characters, at most `maxNameLength` characters.
    public static func cleanName(_ raw: String) -> String {
        let oneLine = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let trimmed = oneLine.trimmingCharacters(in: .whitespaces)
        return String(trimmed.prefix(maxNameLength)).trimmingCharacters(in: .whitespaces)
    }

    private func shown(_ device: PinnedDevice) -> PinnedDevice {
        guard let nick = nicknames[device.recipientHandle] else { return device }
        return PinnedDevice(recipientHandle: device.recipientHandle, name: nick, pinnedAtEpochMs: device.pinnedAtEpochMs)
    }

    // MARK: - Persistence

    private func load() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return }
        let list = try JSONDecoder().decode([Record].self, from: data)
        for record in list where byHandle[record.recipientHandle] == nil {
            order.append(record.recipientHandle)
            byHandle[record.recipientHandle] = PinnedDevice(
                recipientHandle: record.recipientHandle, name: record.name, pinnedAtEpochMs: record.pinnedAtEpochMs
            )
            if let nick = record.nickname, !nick.isEmpty { nicknames[record.recipientHandle] = nick }
        }
    }

    private func persist() throws {
        let list = order.compactMap { handle in
            byHandle[handle].map {
                Record(recipientHandle: $0.recipientHandle, name: $0.name, pinnedAtEpochMs: $0.pinnedAtEpochMs,
                       nickname: nicknames[handle])
            }
        }
        do {
            let data = try JSONEncoder().encode(list)
            try data.write(to: url, options: .atomic)
        } catch {
            throw TrustStoreError.persistenceFailed
        }
    }
}

//
//  ShareHandoff.swift
//  RelayPonyKit
//
//  4.0: how the share extension hands shared items to the app (plan section 17). The extension
//  copies each item into a batch directory in the App Group container and opens the app, which
//  takes the batch and lands on its Send-to sheet. The extension itself never sends.
//
//  Layout, under <App Group>/Handoff/:
//
//      <millis>-<uuid>.partial/        being written by the extension; ignored by the app
//      <millis>-<uuid>/0000/<item>     ready: one numbered slot per shared item, in share order
//
//  A batch becomes ready by a single rename of its directory, so the app never sees half of one.
//  Each item sits in its own slot so two items with the same name (two "image.jpg") both survive
//  with their names intact.
//

import Foundation

public enum ShareHandoff {

    /// The URL the extension opens to bring the app forward.
    public static let openURL = URL(string: "relaypony://send")!

    public static let urlScheme = "relaypony"

    /// Ready batches and stale partials older than this are dropped.
    public static let maxAge: TimeInterval = 24 * 60 * 60

    static let partialSuffix = ".partial"

    /// `<App Group>/Handoff`, or nil when the App Group capability is not configured.
    public static func root(
        fileManager: FileManager = .default,
        groupID: String = SharedContainer.appGroupID
    ) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("Handoff", isDirectory: true)
    }

    /// A batch being written. Call `slot()` once per item, then `seal()`.
    public final class Batch {
        public let directory: URL
        private let name: String
        private let root: URL
        private var next = 0

        fileprivate init(root: URL, name: String) throws {
            self.root = root
            self.name = name
            directory = root.appendingPathComponent(name + ShareHandoff.partialSuffix, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        /// A fresh, empty directory for the next item, in share order.
        public func slot() throws -> URL {
            let digits = String(next)
            let name = String(repeating: "0", count: max(0, 4 - digits.count)) + digits
            let url = directory.appendingPathComponent(name, isDirectory: true)
            next += 1
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// Make the batch visible to the app. Returns the ready directory.
        @discardableResult
        public func seal() throws -> URL {
            let ready = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.moveItem(at: directory, to: ready)
            return ready
        }

        /// Throw the batch away (the share was cancelled or nothing could be read).
        public func discard() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Start a new batch under `root`.
    public static func begin(in root: URL, now: Date = Date()) throws -> Batch {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let millis = Int64(now.timeIntervalSince1970 * 1000)
        return try Batch(root: root, name: "\(millis)-\(UUID().uuidString)")
    }

    /// Ready batches, oldest first. Expired batches and stale partials are removed on the way.
    public static func pending(in root: URL, now: Date = Date()) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        var ready: [(Int64, URL)] = []
        for name in names {
            let url = root.appendingPathComponent(name, isDirectory: true)
            let base = name.hasSuffix(partialSuffix) ? String(name.dropLast(partialSuffix.count)) : name
            guard let millis = base.split(separator: "-", maxSplits: 1).first.flatMap({ Int64($0) }) else {
                try? fm.removeItem(at: url)
                continue
            }
            let age = now.timeIntervalSince1970 - Double(millis) / 1000
            if age > maxAge {
                try? fm.removeItem(at: url)
                continue
            }
            if !name.hasSuffix(partialSuffix) { ready.append((millis, url)) }
        }
        return ready.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Move a ready batch into `destination` and return its items in share order. The batch is
    /// gone from the App Group afterwards. Items may be files or directories.
    public static func take(_ batch: URL, into destination: URL) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let moved = destination.appendingPathComponent(batch.lastPathComponent, isDirectory: true)
        if fm.fileExists(atPath: moved.path) { try fm.removeItem(at: moved) }
        do {
            try fm.moveItem(at: batch, to: moved)
        } catch {
            try fm.copyItem(at: batch, to: moved)
            try? fm.removeItem(at: batch)
        }
        let slots = try fm.contentsOfDirectory(atPath: moved.path).filter { !$0.hasPrefix(".") }.sorted()
        var items: [URL] = []
        for slot in slots {
            let dir = moved.appendingPathComponent(slot, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names.sorted() where !name.hasPrefix(".") {
                items.append(dir.appendingPathComponent(name))
            }
        }
        return items
    }
}

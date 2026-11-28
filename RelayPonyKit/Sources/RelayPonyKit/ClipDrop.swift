//
//  ClipDrop.swift
//  RelayPonyKit
//
//  Clip drops: sending the clipboard (text or a link) as a tiny file, phase 15. A drop is just a
//  very small .txt file on the existing wire, so nothing changes at the protocol layer and a v1.x
//  peer receives it as a plain file. These helpers are pure Foundation so they are testable from
//  `swift test` and shared later by the share extension and the Mac app.
//
//  Naming: clip-yyyyMMdd-HHmmss.txt, digits forced to en_US_POSIX so the name is stable no matter
//  the device language. Detection: a received .txt at or under `maxSniffBytes` is sniffed once;
//  UTF-8 text offers Copy, and a single http(s) URL also offers Open link. Anything bigger or not
//  UTF-8 stays an ordinary file.
//

import Foundation

public enum ClipDrop {

    /// Manifest mime for a plain text drop.
    public static let textMime = "text/plain"
    /// Manifest mime for a drop whose entire content is one http(s) URL.
    public static let urlMime = "text/uri-list"

    /// Only files at or under this size are ever sniffed as clip drops. Drops are tiny by nature;
    /// a large .txt stays an ordinary file.
    public static let maxSniffBytes = 16 * 1024

    /// What a received candidate file turned out to be.
    public enum Sniff: Equatable {
        /// Not a clip drop: empty, too large, or not UTF-8.
        case none
        /// UTF-8 text: offer Copy.
        case text
        /// A single http(s) URL (trimmed): offer Open link as well as Copy.
        case url(String)
    }

    /// The on-disk name for a new drop, e.g. `clip-20260720-143207.txt`.
    public static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "clip-\(formatter.string(from: date)).txt"
    }

    /// True when the trimmed text is exactly one http(s) URL with a host and no internal whitespace.
    public static func isSingleURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return false }
        guard let host = URLComponents(string: trimmed)?.host, !host.isEmpty else { return false }
        return true
    }

    /// Classify a received candidate's bytes. Callers should check the size before reading the
    /// file; the cap is enforced here again as a backstop.
    public static func sniff(_ data: Data) -> Sniff {
        guard !data.isEmpty, data.count <= maxSniffBytes else { return .none }
        guard let text = String(data: data, encoding: .utf8) else { return .none }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .none }
        if isSingleURL(trimmed) { return .url(trimmed) }
        return .text
    }

    /// The manifest mime for outgoing text: `text/uri-list` when it is a single URL, else
    /// `text/plain`. (The file extension stays .txt either way, so every receiver, including a
    /// v1.x build, treats it sensibly.)
    public static func mime(for text: String) -> String {
        isSingleURL(text) ? urlMime : textMime
    }

    /// Write outgoing text to `directory` under a fresh clip name and return the file URL.
    @discardableResult
    public static func write(
        _ text: String,
        to directory: URL,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> URL {
        let url = directory.appendingPathComponent(fileName(for: date, timeZone: timeZone))
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }
}

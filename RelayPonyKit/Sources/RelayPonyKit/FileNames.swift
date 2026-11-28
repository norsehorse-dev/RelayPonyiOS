//
//  FileNames.swift
//  RelayPonyKit
//
//  Filename hygiene for received files. The manifest carries a name the sender chose, and the
//  receiver writes a file by that name; without sanitisation a hostile or malformed name like
//  "../../secret" or "/etc/passwd" could escape the intended directory. Reduces any input to a
//  single safe path segment. Ported from the Android FileNames.
//

import Foundation

public enum FileNames {

    /// Reduce `displayName` to a single safe filename segment, or `fallback` if nothing usable
    /// remains.
    public static func sanitize(_ displayName: String?, fallback: String = "file.bin") -> String {
        let name = displayName ?? ""

        // Keep only the last path segment, dropping any directory components (either separator).
        let afterSlash = name.range(of: "/", options: .backwards)
            .map { String(name[$0.upperBound...]) } ?? name
        let lastSegment = afterSlash.range(of: "\\", options: .backwards)
            .map { String(afterSlash[$0.upperBound...]) } ?? afterSlash

        // Replace path separators and control characters with underscore.
        var scalars = String.UnicodeScalarView()
        for scalar in lastSegment.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar.value <= 0x1f || scalar.value == 0x7f {
                scalars.append("_")
            } else {
                scalars.append(scalar)
            }
        }

        let cleaned = String(scalars)
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))

        return capLength(cleaned.isEmpty ? fallback : cleaned)
    }

    /// Most filesystems cap a name at 255 bytes; stay well under it, in UTF-8 bytes. Same as Android.
    public static let maxNameBytes = 200

    /// Shortens an over-long name to `maxNameBytes` UTF-8 bytes on a scalar boundary, keeping a
    /// short extension (16 characters or fewer, dot included).
    static func capLength(_ name: String) -> String {
        if name.utf8.count <= maxNameBytes { return name }
        var ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex,
           name.distance(from: dot, to: name.endIndex) <= 16 {
            ext = String(name[dot...])
        }
        let stem = name.dropLast(ext.count)
        let budget = maxNameBytes - ext.utf8.count
        var base = String.UnicodeScalarView()
        var used = 0
        for scalar in stem.unicodeScalars {
            let n = String(scalar).utf8.count
            if used + n > budget { break }
            base.append(scalar)
            used += n
        }
        let trimmed = String(base).trimmingCharacters(in: .whitespaces)
        return (trimmed.isEmpty ? "file" : trimmed) + ext
    }
}

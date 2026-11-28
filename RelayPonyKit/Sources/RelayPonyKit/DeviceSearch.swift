//
//  DeviceSearch.swift
//  RelayPonyKit
//
//  Matching for the search field above a list of paired devices (4.1). Mirrors the Android
//  DeviceSearch.kt so the same query finds the same devices on both.
//

import Foundation

public enum DeviceSearch {

    /// A list this long gets a search field; shorter ones are quicker to read than to search.
    public static let minimumCount = 5

    /// Whether a device matches what was typed. Every word of `query` has to appear somewhere in
    /// `fields` (the name shown, and the name the device gave when that differs), in any order.
    /// Case and accents are ignored, so "jose" finds "Jos\u{e9}".
    public static func matches(_ query: String, fields: [String]) -> Bool {
        let words = fold(query).split(separator: " ").map(String.init)
        if words.isEmpty { return true }
        let haystack = fields.map(fold)
        return words.allSatisfy { word in haystack.contains { $0.contains(word) } }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

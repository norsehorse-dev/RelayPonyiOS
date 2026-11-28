//
//  ClipDropTests.swift
//  RelayPonyKitTests
//
//  Phase 15: the clip-drop helpers — naming stability across locales, single-URL detection, the
//  sniff classification (including the size cap and non-UTF-8 rejection), and the write helper.
//

import XCTest
@testable import RelayPonyKit

final class ClipDropTests: XCTestCase {

    func testFileName_isStable_andLocaleIndependent() {
        // 2026-07-20 14:32:07 UTC, named in UTC so the expectation is exact.
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 20
        components.hour = 14; components.minute = 32; components.second = 7
        var calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(identifier: "UTC")!
        calendar.timeZone = utc
        let date = calendar.date(from: components)!
        XCTAssertEqual(ClipDrop.fileName(for: date, timeZone: utc), "clip-20260720-143207.txt")
    }

    func testIsSingleURL() {
        XCTAssertTrue(ClipDrop.isSingleURL("https://example.com/a?b=1"))
        XCTAssertTrue(ClipDrop.isSingleURL("  https://example.com  \n"))   // trimmed
        XCTAssertTrue(ClipDrop.isSingleURL("HTTP://EXAMPLE.COM/path"))
        XCTAssertFalse(ClipDrop.isSingleURL("example.com"))                // no scheme
        XCTAssertFalse(ClipDrop.isSingleURL("ftp://example.com"))          // wrong scheme
        XCTAssertFalse(ClipDrop.isSingleURL("https://"))                   // no host
        XCTAssertFalse(ClipDrop.isSingleURL("https://example.com and more"))
        XCTAssertFalse(ClipDrop.isSingleURL("line one\nhttps://example.com"))
        XCTAssertFalse(ClipDrop.isSingleURL(""))
    }

    func testMime() {
        XCTAssertEqual(ClipDrop.mime(for: "https://example.com"), ClipDrop.urlMime)
        XCTAssertEqual(ClipDrop.mime(for: "a note to self"), ClipDrop.textMime)
    }

    func testSniff_classifies() {
        XCTAssertEqual(ClipDrop.sniff(Data("hello there".utf8)), .text)
        XCTAssertEqual(
            ClipDrop.sniff(Data("  https://example.com/x \n".utf8)),
            .url("https://example.com/x")
        )
        XCTAssertEqual(ClipDrop.sniff(Data()), .none)
        XCTAssertEqual(ClipDrop.sniff(Data("   \n  ".utf8)), .none)        // whitespace only
        XCTAssertEqual(ClipDrop.sniff(Data([0xFF, 0xFE, 0x00, 0xC1])), .none) // not UTF-8
        XCTAssertEqual(
            ClipDrop.sniff(Data(repeating: UInt8(ascii: "a"), count: ClipDrop.maxSniffBytes + 1)),
            .none
        )
        XCTAssertEqual(
            ClipDrop.sniff(Data(repeating: UInt8(ascii: "a"), count: ClipDrop.maxSniffBytes)),
            .text
        )
    }

    func testWrite_roundTrips() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipdrop-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let text = "två words, ünïcode too"
        let url = try ClipDrop.write(text, to: dir)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("clip-"))
        XCTAssertTrue(url.lastPathComponent.hasSuffix(".txt"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }
}

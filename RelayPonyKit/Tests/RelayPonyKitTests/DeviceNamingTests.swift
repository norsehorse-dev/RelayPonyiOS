//
//  DeviceNamingTests.swift
//  RelayPonyKitTests
//
//  4.1: nicknames for paired devices and the device search match.
//

import XCTest
@testable import RelayPonyKit

final class DeviceNamingTests: XCTestCase {

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString).json")
    }

    func testNickname_winsOverGivenNameAndSurvivesRelaunch() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try FileTrustStore(fileURL: url)
        try store.pin(handle: "age1aaa", name: "Pixel 8", nowMs: 5)
        try store.rename("age1aaa", nickname: "  Kitchen phone ")

        XCTAssertEqual(store.get("age1aaa")?.name, "Kitchen phone")
        XCTAssertEqual(store.givenName("age1aaa"), "Pixel 8")

        let reopened = try FileTrustStore(fileURL: url)
        XCTAssertEqual(reopened.all().map(\.name), ["Kitchen phone"])
        XCTAssertEqual(reopened.get("age1aaa")?.pinnedAtEpochMs, 5)
        XCTAssertEqual(reopened.givenName("age1aaa"), "Pixel 8")
    }

    func testNickname_pinningAgainKeepsIt() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try FileTrustStore(fileURL: url)
        try store.pin(handle: "age1aaa", name: "Pixel 8", nowMs: 5)
        try store.rename("age1aaa", nickname: "Kitchen phone")
        try store.pin(handle: "age1aaa", name: "Pixel 8 Pro", nowMs: 9)

        XCTAssertEqual(store.get("age1aaa")?.name, "Kitchen phone")
        XCTAssertEqual(store.givenName("age1aaa"), "Pixel 8 Pro")
    }

    func testNickname_blankOrSameAsGivenClearsIt() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try FileTrustStore(fileURL: url)
        try store.pin(handle: "age1aaa", name: "Pixel 8", nowMs: 5)
        try store.rename("age1aaa", nickname: "Kitchen phone")
        try store.rename("age1aaa", nickname: "   ")
        XCTAssertNil(store.nickname("age1aaa"))
        XCTAssertEqual(store.get("age1aaa")?.name, "Pixel 8")

        try store.rename("age1aaa", nickname: "Pixel 8")
        XCTAssertNil(store.nickname("age1aaa"))
    }

    func testNickname_removedWithThePinAndIgnoredForUnknownHandles() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try FileTrustStore(fileURL: url)
        try store.rename("age1zzz", nickname: "Nobody")
        XCTAssertNil(store.nickname("age1zzz"))

        try store.pin(handle: "age1aaa", name: "Pixel 8", nowMs: 5)
        try store.rename("age1aaa", nickname: "Kitchen phone")
        try store.remove("age1aaa")
        try store.pin(handle: "age1aaa", name: "Pixel 8", nowMs: 6)
        XCTAssertEqual(store.get("age1aaa")?.name, "Pixel 8")
    }

    func testFileFromBefore41_stillLoads() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let old = [PinnedDevice(recipientHandle: "age1aaa", name: "Pixel 8", pinnedAtEpochMs: 5)]
        try JSONEncoder().encode(old).write(to: url)

        let store = try FileTrustStore(fileURL: url)
        XCTAssertEqual(store.all(), old)
        XCTAssertNil(store.nickname("age1aaa"))
    }

    func testCleanName_oneLineAndCapped() {
        XCTAssertEqual(FileTrustStore.cleanName(" Kit\nchen "), "Kitchen")
        XCTAssertEqual(FileTrustStore.cleanName(String(repeating: "a", count: 50)).count, FileTrustStore.maxNameLength)
    }

    func testSearch_everyWordAnyOrderIgnoringCaseAndAccents() {
        XCTAssertTrue(DeviceSearch.matches("", fields: ["Pixel 8"]))
        XCTAssertTrue(DeviceSearch.matches("  ", fields: ["Pixel 8"]))
        XCTAssertTrue(DeviceSearch.matches("pix", fields: ["Pixel 8"]))
        XCTAssertTrue(DeviceSearch.matches("8 pixel", fields: ["Pixel 8"]))
        XCTAssertTrue(DeviceSearch.matches("jose", fields: ["Jos\u{e9}'s iPhone"]))
        XCTAssertTrue(DeviceSearch.matches("pixel", fields: ["Kitchen phone", "Pixel 8"]))
        XCTAssertFalse(DeviceSearch.matches("pixel 9", fields: ["Pixel 8"]))
    }
}

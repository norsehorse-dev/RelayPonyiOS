//
//  SharedContainerTests.swift
//  RelayPonyKitTests
//
//  Phase 17: the trust-store migration decision. Exercised entirely with temp directories so the
//  test never touches a real App Group container (which `swift test` on a Mac would not have
//  anyway). The keychain side of phase 17 is intentionally not covered here, matching the
//  existing note in KeychainIdentityStore: keychain access from a terminal test process is
//  unreliable, so it is verified on device.
//

import XCTest
@testable import RelayPonyKit

final class SharedContainerTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sharedcontainer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    func testNoGroup_fallsBackToLegacy() {
        let legacy = dir.appendingPathComponent("trust.json")
        XCTAssertEqual(SharedContainer.migrateIfNeeded(legacy: legacy, shared: nil), legacy)
    }

    func testFirstRun_copiesLegacyIntoShared_keepingBackup() throws {
        let legacy = dir.appendingPathComponent("trust.json")
        let shared = dir.appendingPathComponent("group-trust.json")
        try write("[the pairings]", to: legacy)

        let chosen = SharedContainer.migrateIfNeeded(legacy: legacy, shared: shared)

        XCTAssertEqual(chosen, shared)
        XCTAssertEqual(try String(contentsOf: shared, encoding: .utf8), "[the pairings]")
        // The original stays behind as a backup.
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testExistingShared_isNeverOverwritten() throws {
        let legacy = dir.appendingPathComponent("trust.json")
        let shared = dir.appendingPathComponent("group-trust.json")
        try write("stale legacy", to: legacy)
        try write("current shared", to: shared)

        let chosen = SharedContainer.migrateIfNeeded(legacy: legacy, shared: shared)

        XCTAssertEqual(chosen, shared)
        XCTAssertEqual(try String(contentsOf: shared, encoding: .utf8), "current shared")
    }

    func testFreshInstall_noLegacy_usesShared() {
        let legacy = dir.appendingPathComponent("trust.json")
        let shared = dir.appendingPathComponent("group-trust.json")

        let chosen = SharedContainer.migrateIfNeeded(legacy: legacy, shared: shared)

        XCTAssertEqual(chosen, shared)
        // Nothing to copy; the store starts empty at the shared URL.
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.path))
    }
}

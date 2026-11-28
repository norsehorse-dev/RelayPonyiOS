//
//  ShareHandoffTests.swift
//  RelayPonyKitTests
//

import XCTest
@testable import RelayPonyKit

final class ShareHandoffTests: XCTestCase {
    private var root: URL!
    private var dest: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = base.appendingPathComponent("Handoff")
        dest = base.appendingPathComponent("shared")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func write(_ text: String, named name: String, in batch: ShareHandoff.Batch) throws {
        try Data(text.utf8).write(to: try batch.slot().appendingPathComponent(name))
    }

    func testPartialBatchIsInvisibleUntilSealed() throws {
        let batch = try ShareHandoff.begin(in: root)
        try write("a", named: "a.txt", in: batch)
        XCTAssertEqual(ShareHandoff.pending(in: root), [])
        let ready = try batch.seal()
        XCTAssertEqual(ShareHandoff.pending(in: root).map(\.lastPathComponent), [ready.lastPathComponent])
    }

    func testTakeKeepsShareOrderAndDuplicateNames() throws {
        let batch = try ShareHandoff.begin(in: root)
        try write("one", named: "image.jpg", in: batch)
        try write("two", named: "image.jpg", in: batch)
        try write("three", named: "a.txt", in: batch)
        let ready = try batch.seal()

        let items = try ShareHandoff.take(ready, into: dest)
        XCTAssertEqual(items.map(\.lastPathComponent), ["image.jpg", "image.jpg", "a.txt"])
        XCTAssertEqual(try items.map { try String(contentsOf: $0, encoding: .utf8) }, ["one", "two", "three"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready.path))
        XCTAssertEqual(ShareHandoff.pending(in: root), [])
    }

    func testDirectoryItemsComeThroughWhole() throws {
        let batch = try ShareHandoff.begin(in: root)
        let folder = try batch.slot().appendingPathComponent("Trip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("note.txt"))
        let items = try ShareHandoff.take(try batch.seal(), into: dest)
        XCTAssertEqual(items.count, 1)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: items[0].path, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: items[0].appendingPathComponent("note.txt").path))
    }

    func testPendingIsOldestFirstAndDropsExpiredAndStale() throws {
        let now = Date()
        let old = try ShareHandoff.begin(in: root, now: now.addingTimeInterval(-60))
        try write("old", named: "o.txt", in: old)
        let oldReady = try old.seal()
        let new = try ShareHandoff.begin(in: root, now: now)
        try write("new", named: "n.txt", in: new)
        let newReady = try new.seal()

        let expired = try ShareHandoff.begin(in: root, now: now.addingTimeInterval(-ShareHandoff.maxAge - 10))
        try write("gone", named: "g.txt", in: expired)
        let expiredReady = try expired.seal()
        let stale = try ShareHandoff.begin(in: root, now: now.addingTimeInterval(-ShareHandoff.maxAge - 10))
        let junk = root.appendingPathComponent("not-a-batch")
        try FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)

        XCTAssertEqual(ShareHandoff.pending(in: root, now: now), [oldReady, newReady])
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredReady.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: junk.path))
    }

    func testDiscardLeavesNothing() throws {
        let batch = try ShareHandoff.begin(in: root)
        try write("a", named: "a.txt", in: batch)
        batch.discard()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testMissingRootIsEmpty() {
        XCTAssertEqual(ShareHandoff.pending(in: root), [])
    }
}

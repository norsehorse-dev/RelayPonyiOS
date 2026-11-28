//
//  SafeZipTests.swift
//  RelayPonyKitTests
//
//  The folder extractor against the shared corpus (vectors/zip_corpus.json, written by
//  vectors/gen_zip_corpus.py). The Android SafeZipTests assert the same outcomes.
//

import XCTest
@testable import RelayPonyKit

final class MemorySink: ZipSink {
    var data = Data()
    func write(_ bytes: UnsafeRawBufferPointer) throws { data.append(contentsOf: bytes) }
    func close() throws {}
}

final class SafeZipTests: XCTestCase {

    private func corpus() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("vectors/zip_corpus.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func limits(_ c: [String: Any], defaults d: [String: Any]) -> TransferLimits {
        let l = c["limits"] as? [String: Any] ?? [:]
        func value(_ key: String) -> Any? { l[key] ?? d[key] }
        func num(_ key: String) -> Int64 { (value(key) as? NSNumber)?.int64Value ?? 0 }
        let free = value("freeBytes") as? NSNumber
        return TransferLimits(
            maxFileBytes: num("maxFileBytes"),
            maxTransferBytes: num("maxTransferBytes"),
            maxEntries: Int(num("maxEntries")),
            freeSpaceMarginBytes: num("freeSpaceMarginBytes"),
            freeBytes: free.map { n -> @Sendable () -> Int64 in
                let v = n.int64Value
                return { v }
            }
        )
    }

    func testCorpus() throws {
        let doc = try corpus()
        let defaults = try XCTUnwrap(doc["defaults"] as? [String: Any])
        let cases = try XCTUnwrap(doc["cases"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 50)
        for c in cases {
            let id = c["id"] as! String
            let bytes = try XCTUnwrap(Data(base64Encoded: c["zip"] as! String), id)
            let expect = c["expect"] as! [String: Any]
            let source = DataZipSource(bytes)
            var written: [String: MemorySink] = [:]
            var phase = "plan"
            var plan: SafeZip.Plan?
            var failure: Error?
            do {
                let p = try SafeZip.plan(source, archiveName: c["archiveName"] as! String,
                                         limits: limits(c, defaults: defaults))
                phase = "extract"
                try SafeZip.extract(source, plan: p) { f in
                    let sink = MemorySink()
                    written[f.path] = sink
                    return sink
                }
                plan = p
            } catch {
                failure = error
            }

            if let wanted = expect["error"] as? String {
                let got = failure as? UnsafeArchiveError
                XCTAssertEqual(got?.reason.rawValue, wanted, "\(id): got \(String(describing: failure))")
                XCTAssertEqual(phase, expect["phase"] as? String, "\(id) phase")
                if id == "size_lie_bomb" {
                    XCTAssertTrue(written.values.allSatisfy { $0.data.count <= 1000 }, "wrote past the declared size")
                }
                continue
            }
            guard let plan else {
                XCTFail("\(id): threw \(String(describing: failure))")
                continue
            }
            XCTAssertEqual(plan.root, expect["root"] as? String, "\(id) root")
            let files = expect["files"] as! [[String: Any]]
            XCTAssertEqual(plan.files.map(\.path), files.map { $0["path"] as! String }, "\(id) paths")
            for f in files {
                let path = f["path"] as! String
                let got = written[path].map { String(decoding: $0.data, as: UTF8.self) }
                XCTAssertEqual(got, f["content"] as? String, "\(id) \(path)")
            }
            XCTAssertEqual(plan.dirs, expect["dirs"] as? [String], "\(id) dirs")
            XCTAssertEqual(plan.skipped, (expect["skipped"] as? NSNumber)?.intValue, "\(id) skipped")
        }
    }

    /// The system zipper's output, end to end: zip a real folder, plan, extract to disk.
    func testSystemZipRoundTrip() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("safezip-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let folder = work.appendingPathComponent("Holiday", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("trip"), withIntermediateDirectories: true)
        try fm.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let blob = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 7) })
        try blob.write(to: folder.appendingPathComponent("trip/b.bin"))
        try Data("c".utf8).write(to: folder.appendingPathComponent("Caf\u{e9}.txt"))

        let measured = FolderZipper.measure(folder: folder)
        XCTAssertEqual(measured.bytes, Int64(5 + 300_000 + 1))

        let zip = try FolderZipper.zip(folder: folder, into: work.appendingPathComponent("out"))
        XCTAssertEqual(zip.lastPathComponent, "Holiday.zip")

        let source = try FileZipSource(url: zip)
        let plan = try SafeZip.plan(source, archiveName: zip.lastPathComponent)
        XCTAssertEqual(plan.root, "Holiday")
        XCTAssertEqual(Set(plan.files.map(\.path)), ["a.txt", "trip/b.bin", "Caf\u{e9}.txt"])

        let dest = work.appendingPathComponent("extracted/\(plan.root)", isDirectory: true)
        try SafeZip.extract(source, plan: plan) { f in
            let url = dest.appendingPathComponent(f.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try FileZipSink(url: url)
        }
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("trip/b.bin")), blob)
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8), "alpha")
    }
}

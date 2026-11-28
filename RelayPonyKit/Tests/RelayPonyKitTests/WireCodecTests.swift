//
//  WireCodecTests.swift
//  RelayPonyKitTests
//
//  Mirrors the Android transport WireCodecTests: frame round trips, EOF behavior, the unicode
//  HELLO round trip, truncation rejection, and the frame-chunk bridge round trip across sizes
//  that straddle the 64 KiB chunk boundary. Phase 16 adds the version-byte enforcement cases
//  and pins the trailing-bytes tolerance wire v2 will rely on.
//

import XCTest
@testable import RelayPonyKit

final class WireCodecTests: XCTestCase {

    func testFrame_roundTrips() throws {
        let payload = MemStream.randomData(1000)
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.manifest, payload: payload)
        }
        let frame = try XCTUnwrap(try WireProtocol.readFrame(MemStream.reader(wire)))
        XCTAssertEqual(frame.type, WireProtocol.manifest)
        XCTAssertEqual(frame.payload, payload)
    }

    func testReadFrame_returnsNilAtEOF() throws {
        XCTAssertNil(try WireProtocol.readFrame(MemStream.reader(Data())))
    }

    func testHello_roundTrips_withUnicode() throws {
        let name = "Robin's Phone \u{00e9}\u{00f1}"
        let handle = "age1qwertyexample"
        let wire = try MemStream.write { out in
            try WireProtocol.writeHello(out, schemeId: 0x01, deviceName: name, recipientHandle: handle)
        }
        let hello = try WireProtocol.readHello(MemStream.reader(wire))
        XCTAssertEqual(hello.version, WireProtocol.wireVersion)
        XCTAssertEqual(hello.schemeId, 0x01)
        XCTAssertEqual(hello.deviceName, name)
        XCTAssertEqual(hello.recipientHandle, handle)
    }

    func testTruncatedFrame_throws() {
        // type=MANIFEST, length declares 100 bytes, but no payload follows.
        let bytes = Data([WireProtocol.manifest, 0, 0, 0, 100])
        XCTAssertThrowsError(try WireProtocol.readFrame(MemStream.reader(bytes)))
    }

    // MARK: - Phase 16: version enforcement

    /// Hand-build a HELLO body: [version][scheme][u16 nameLen][name][u16 handleLen][handle] + extra.
    private func helloBody(version: Int, name: String = "A", handle: String = "h", trailing: [UInt8] = []) -> Data {
        var body = Data()
        body.append(UInt8(version & 0xff))
        body.append(0x01)
        let nameBytes = Data(name.utf8)
        body.append(UInt8((nameBytes.count >> 8) & 0xff))
        body.append(UInt8(nameBytes.count & 0xff))
        body.append(nameBytes)
        let handleBytes = Data(handle.utf8)
        body.append(UInt8((handleBytes.count >> 8) & 0xff))
        body.append(UInt8(handleBytes.count & 0xff))
        body.append(handleBytes)
        body.append(contentsOf: trailing)
        return body
    }

    func testHello_rejectsFutureVersion() throws {
        let future = WireProtocol.maxWireVersion + 1
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.hello, payload: helloBody(version: future))
        }
        XCTAssertThrowsError(try WireProtocol.readHello(MemStream.reader(wire))) { error in
            XCTAssertEqual(
                error as? WireProtocol.WireError,
                .unsupportedVersion(got: future)
            )
        }
    }

    func testHello_rejectsVersionZero() throws {
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.hello, payload: helloBody(version: 0))
        }
        XCTAssertThrowsError(try WireProtocol.readHello(MemStream.reader(wire))) { error in
            XCTAssertEqual(
                error as? WireProtocol.WireError,
                .unsupportedVersion(got: 0)
            )
        }
    }

    /// Wire v2 will append capability bytes after the handle. Today's parser must keep ignoring
    /// trailing bytes on a current-version HELLO — this pin is what makes that extension safe.
    func testHello_toleratesTrailingBytes() throws {
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(
                out,
                type: WireProtocol.hello,
                payload: helloBody(version: WireProtocol.wireVersion, name: "Robin", handle: "age1x", trailing: [0xaa, 0xbb, 0xcc])
            )
        }
        let hello = try WireProtocol.readHello(MemStream.reader(wire))
        XCTAssertEqual(hello.version, WireProtocol.wireVersion)
        XCTAssertEqual(hello.deviceName, "Robin")
        XCTAssertEqual(hello.recipientHandle, "age1x")
    }

    // MARK: - Phase 21 (B2): HELLO v2 codec

    func testHelloV2_roundTripsCaps() throws {
        let caps: UInt16 = WireProtocol.Caps.wantAckFlow | WireProtocol.Caps.resume
        let wire = try MemStream.write { out in
            try WireProtocol.writeHelloV2(out, schemeId: 0x01, deviceName: "Mac", recipientHandle: "age1z", caps: caps)
        }
        let hello = try WireProtocol.readHello(MemStream.reader(wire))
        XCTAssertEqual(hello.version, 2)             // version 2 is now accepted
        XCTAssertEqual(hello.schemeId, 0x01)
        XCTAssertEqual(hello.deviceName, "Mac")
        XCTAssertEqual(hello.recipientHandle, "age1z")
        XCTAssertEqual(hello.caps, caps)
    }

    func testReadHello_v1HasNoCaps() throws {
        let wire = try MemStream.write { out in
            try WireProtocol.writeHello(out, schemeId: 0x01, deviceName: "Old", recipientHandle: "age1old")
        }
        let hello = try WireProtocol.readHello(MemStream.reader(wire))
        XCTAssertEqual(hello.version, 1)
        XCTAssertEqual(hello.caps, 0)
    }

    /// Locks the v2 wire bytes to PROTOCOL_v2_draft.md vector V-2 (name "A", handle "h", caps bits
    /// 0+1 -> little-endian 03 00), so the encoding can never drift from the spec unnoticed.
    func testHelloV2_matchesSpecVector() throws {
        let caps: UInt16 = WireProtocol.Caps.wantAckFlow | WireProtocol.Caps.resume
        let wire = try MemStream.write { out in
            try WireProtocol.writeHelloV2(out, schemeId: 0x01, deviceName: "A", recipientHandle: "h", caps: caps)
        }
        let expected = Data([
            0x01, 0x00, 0x00, 0x00, 0x0C,      // type HELLO, u32 length 12
            0x02, 0x01,                         // version 2, scheme 1
            0x00, 0x01, 0x41,                   // nameLen 1, "A"
            0x00, 0x01, 0x68,                   // handleLen 1, "h"
            0x00, 0x02, 0x03, 0x00,             // capsLen 2, caps 03 00
        ])
        XCTAssertEqual(wire, expected)
    }

    func testChunkBridges_roundTripFileBody_acrossSizes() throws {
        let sizes = [0, 1, 100, 65_535, 65_536, 65_537, 200_000]
        for size in sizes {
            let data = MemStream.randomData(size)

            let wire = try MemStream.write { out in
                try WireProtocol.writeFrame(out, type: WireProtocol.fileBegin, payload: Data())
                let sink = FrameChunkSink(out: out)
                // Write with awkward splits to prove the bridge is split-agnostic.
                var o = 0
                for w in [7, 1, 65_000, 5_000, size] {
                    let take = Swift.min(w, size - o)
                    if take > 0 {
                        try sink.write(data.subdata(in: o..<(o + take)))
                        o += take
                    }
                }
                try sink.finish()
                try WireProtocol.writeFrame(out, type: WireProtocol.fileEnd, payload: Data())
                try WireProtocol.writeFrame(out, type: WireProtocol.done, payload: Data())
            }

            let input = MemStream.reader(wire)
            let begin = try XCTUnwrap(try WireProtocol.readFrame(input))
            XCTAssertEqual(begin.type, WireProtocol.fileBegin, "FILE_BEGIN missing at size \(size)")
            let body = try FrameChunkSource(input: input).readAll()
            XCTAssertEqual(body, data, "file body mismatch at size \(size)")
            let done = try XCTUnwrap(try WireProtocol.readFrame(input))
            XCTAssertEqual(done.type, WireProtocol.done, "DONE not positioned correctly at size \(size)")
        }
    }
}

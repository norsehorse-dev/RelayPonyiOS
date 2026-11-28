//
//  BackpressureWriterTests.swift
//  RelayPonyKitTests
//
//  The WAN send's backpressure: bytes pass through in order, memory is capped, a dead peer fails.
//  Mirrors the Android BackpressureOutputStreamTests.
//

import XCTest
@testable import RelayPonyKit

final class BackpressureWriterTests: XCTestCase {

    /// A stream that "acknowledges" `drainPerPoll` bytes each time the writer waits.
    private final class FakeStream {
        let drainPerPoll: Int64
        var received = Data()
        var held: Int64 = 0
        var peak: Int64 = 0
        init(drainPerPoll: Int64) { self.drainPerPoll = drainPerPoll }
        func write(_ d: Data) { received.append(d); held += Int64(d.count); peak = max(peak, held) }
        func drain() { held = max(0, held - drainPerPoll) }
    }

    func testBytesArriveInOrder_andHeldBytesStayNearTheHighWaterMark() throws {
        let s = FakeStream(drainPerPoll: 32 * 1024)
        var t: Int64 = 0
        let out = BackpressureWriter(sink: s.write, buffered: { s.held },
                                     highWater: 256 * 1024, chunk: 16 * 1024,
                                     clock: { t }, pause: { t += $0; s.drain() })
        let data = Data((0..<5_000_000).map { UInt8($0 * 7 % 251) })
        var off = 0
        while off < data.count {
            let n = min(10_007, data.count - off)
            try out.write(data.subdata(in: off..<(off + n)))
            off += n
        }
        try out.flush()
        XCTAssertEqual(s.received, data)
        XCTAssertEqual(out.written, Int64(data.count))
        XCTAssertLessThanOrEqual(s.peak, 256 * 1024 + 16 * 1024)
    }

    func testAPeerThatStopsAcknowledging_failsTheWrite() {
        let s = FakeStream(drainPerPoll: 0)
        var t: Int64 = 0
        let out = BackpressureWriter(sink: s.write, buffered: { s.held },
                                     highWater: 64 * 1024, stallMs: 5_000, chunk: 16 * 1024,
                                     clock: { t }, pause: { t += $0 })
        XCTAssertThrowsError(try out.write(Data(count: 1_000_000))) { e in
            XCTAssertEqual(e as? BackpressureWriter.Failure, .stalled)
        }
        XCTAssertGreaterThanOrEqual(t, 5_000)
    }

    func testCancellingEndsTheWaitAtOnce() {
        let s = FakeStream(drainPerPoll: 0)
        var cancelled = false
        var t: Int64 = 0
        let out = BackpressureWriter(sink: s.write, buffered: { s.held }, cancelled: { cancelled },
                                     highWater: 64 * 1024, chunk: 16 * 1024,
                                     clock: { t }, pause: { t += $0; if t > 100 { cancelled = true } })
        XCTAssertThrowsError(try out.write(Data(count: 1_000_000))) { e in
            XCTAssertEqual(e as? BackpressureWriter.Failure, .cancelled)
        }
        XCTAssertLessThan(t, 1_000)
    }

    func testSlowButSteadyProgress_isNotAStall() throws {
        let s = FakeStream(drainPerPoll: 1)
        var t: Int64 = 0
        let out = BackpressureWriter(sink: s.write, buffered: { s.held },
                                     highWater: 1024, stallMs: 50, chunk: 512,
                                     clock: { t }, pause: { t += $0; s.drain() })
        try out.write(Data(count: 4096))
        try out.flush()
        XCTAssertEqual(s.received.count, 4096)
    }
}

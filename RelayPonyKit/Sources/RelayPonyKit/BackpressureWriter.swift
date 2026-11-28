//
//  BackpressureWriter.swift
//  RelayPonyKit
//
//  Feeds a reliable stream (PonyDirect direct, or the relay-forward channel) from Session.send, so
//  a WAN send is encrypted from disk as it goes instead of being built in memory first (4.0).
//  Twin of the Android BackpressureOutputStream.
//
//  Bytes are passed on in `chunk`-sized pieces. Before each piece it waits until the stream holds
//  fewer than `highWater` unacknowledged bytes, so memory stays near `highWater` whatever the file
//  size. If the stream stops draining for `stallMs` the write fails (the peer went away), and
//  `cancelled` ends the wait at once when the transfer is abandoned.
//

import Foundation

public final class BackpressureWriter: ByteWriter {

    public static let highWaterBytes: Int64 = 8 << 20
    public static let stallMs: Int64 = 60_000
    public static let chunkBytes = 64 * 1024
    private static let pollMs: Int64 = 10

    public enum Failure: Error, LocalizedError, Equatable {
        case cancelled
        case stalled
        public var errorDescription: String? {
            switch self {
            case .cancelled: return "The send was cancelled."
            case .stalled: return "The other device stopped acknowledging."
            }
        }
    }

    private let sink: (Data) -> Void
    private let buffered: () -> Int64
    private let cancelled: () -> Bool
    private let highWater: Int64
    private let stallMs: Int64
    private let chunk: Int
    private let clock: () -> Int64
    private let pause: (Int64) -> Void

    private var buf = Data()
    /// Total bytes handed to the sink.
    public private(set) var written: Int64 = 0

    public init(sink: @escaping (Data) -> Void,
                buffered: @escaping () -> Int64,
                cancelled: @escaping () -> Bool = { false },
                highWater: Int64 = BackpressureWriter.highWaterBytes,
                stallMs: Int64 = BackpressureWriter.stallMs,
                chunk: Int = BackpressureWriter.chunkBytes,
                clock: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
                pause: @escaping (Int64) -> Void = { usleep(useconds_t($0 * 1000)) }) {
        self.sink = sink
        self.buffered = buffered
        self.cancelled = cancelled
        self.highWater = highWater
        self.stallMs = stallMs
        self.chunk = chunk
        self.clock = clock
        self.pause = pause
        buf.reserveCapacity(chunk)
    }

    public func write(_ data: Data) throws {
        var idx = data.startIndex
        while idx < data.endIndex {
            let take = Swift.min(chunk - buf.count, data.endIndex - idx)
            buf.append(data[idx..<(idx + take)])
            idx += take
            if buf.count == chunk { try push() }
        }
    }

    /// Pass on whatever is buffered. Call once Session.send returns.
    public func flush() throws { if !buf.isEmpty { try push() } }

    private func push() throws {
        try waitForRoom()
        let piece = buf
        buf = Data()
        buf.reserveCapacity(chunk)
        sink(piece)
        written += Int64(piece.count)
    }

    private func waitForRoom() throws {
        var lowest = buffered()
        var since = clock()
        while true {
            if cancelled() { throw Failure.cancelled }
            let held = buffered()
            if held < highWater { return }
            if held < lowest { lowest = held; since = clock() }
            else if clock() - since >= stallMs { throw Failure.stalled }
            pause(Self.pollMs)
        }
    }
}

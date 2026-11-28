//
//  LanPair.swift
//  RelayPonyKit
//
//  The LAN half of pairing delivery (PROTOCOL_v3 section 4.5). The sender opens one connection to a
//  peer's listener, writes one PAIR frame carrying a sealed PAIR_REQ or PAIR_ACK, and closes. The
//  listener reads a connection's first byte to tell a PAIR frame from a session's HELLO.
//
//  Only send to a peer that advertised `pr=1`. The message is age-sealed to the intended handle, so
//  a forged advertisement that draws it to the wrong device learns nothing, and the relay copy goes
//  out either way.
//

import Foundation
import Network

public enum LanPair {

    /// How long a new connection may stay silent before its first frame.
    public static let firstFrameTimeout: TimeInterval = 30

    public enum Inbound {
        /// One sealed pairing message. The connection is done.
        case pair(Data)
        /// A transfer session: read it from this reader, which still starts at the HELLO.
        case session(ByteReader)
        /// The peer connected and left, or sent a PAIR frame that was malformed or too large.
        case closed
    }

    /// Look at the first frame of an inbound connection and decide which kind it is.
    public static func classify(_ input: ByteReader) throws -> Inbound {
        let first = try input.read(maxLength: 1)
        guard let type = first.first else { return .closed }
        let reader = PrefixedReader(prefix: first, base: input)
        guard type == WireProtocol.pair else { return .session(reader) }
        // A bad PAIR frame is dropped quietly: the relay copy is the fallback, and it is no reason
        // to report a failed transfer.
        guard let frame = try? WireProtocol.readFrame(reader) else { return .closed }
        return .pair(frame.payload)
    }

    /// Write one PAIR frame to `out`.
    public static func write(_ sealed: Data, to out: ByteWriter) throws {
        try WireProtocol.writeFrame(out, type: WireProtocol.pair, payload: sealed)
    }

    /// Deliver `sealed` to the listener at `endpoint`. Blocks; call off the main thread. Throws on
    /// any network failure, which the caller treats as best effort.
    public static func send(to endpoint: NWEndpoint, sealed: Data, timeout: TimeInterval = 3) throws {
        let connection = NWConnection(to: endpoint, using: RelayPonyNetwork.parameters())
        let transport = NWConnectionTransport(connection: connection)
        defer { transport.cancel() }
        try transport.start(timeout: timeout)
        try write(sealed, to: transport)
    }
}

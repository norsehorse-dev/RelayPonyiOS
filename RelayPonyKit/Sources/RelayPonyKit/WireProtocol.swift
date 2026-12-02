//
//  WireProtocol.swift
//  RelayPonyKit
//
//  The RelayPony wire protocol: length-prefixed, scheme-tagged frames. A direct port of the
//  Android transport WireProtocol, kept byte-identical so an iPhone and an Android phone can
//  trade files over shared Wi-Fi. See PROTOCOL.md for the authoritative spec.
//
//  Frame layout: [1 byte type][4 byte big-endian uint32 length][length bytes payload].
//
//  Session order (sender -> receiver):
//    HELLO, MANIFEST, (FILE_BEGIN, FILE_CHUNK*, FILE_END) per file, DONE.
//  ACK is reserved and is not sent in the current one-directional flow.
//
//  HELLO is the only structured frame and uses an explicit binary layout (no JSON):
//    [1 byte wireVersion][1 byte schemeId][2 byte u16 nameLen][name UTF-8]
//    [2 byte u16 handleLen][handle UTF-8]
//
//  This format is frozen at WIRE_VERSION 1; any change is breaking and must bump the version.
//
//  Phase 16 (wire v2 prep): the version byte is now actually enforced on read — a HELLO whose
//  version is outside 1...wireVersion is rejected with `unsupportedVersion` instead of being
//  silently accepted, which is what the byte was always for. Trailing payload bytes after the
//  handle remain ignored, deliberately: wire v2 will append capability bytes there, and this
//  parser's tolerance (pinned by a test) is what makes that extension safe. The maximum version
//  a build speaks is also advertised in the discovery TXT record; see DiscoveryTXT in
//  BonjourTransport.swift.
//
//  I/O runs over the ByteReader / ByteWriter abstraction so the same code serves an in-memory
//  loopback, a file, or a live NWConnection.
//

import Foundation

public enum WireProtocol {

    public static let wireVersion: Int = 1

    /// The highest wire version this build speaks. v1 stays the frozen monologue; v2 adds the
    /// HELLO handshake (see writeHelloV2 / readHello caps). Advertised as `mw` in discovery and the
    /// acceptance ceiling in readHello. Bump this — not `wireVersion` — when teaching a new version.
    public static let maxWireVersion: Int = 2

    /// Capability bits negotiated in HELLO v2 (little-endian bitmask). Frozen for the 2.0 release;
    /// new features take new bits, never new versions. See PROTOCOL_v2_draft.md §4.
    public enum Caps {
        public static let wantAckFlow: UInt16 = 1 << 0
        public static let resume: UInt16      = 1 << 1
        public static let sha256: UInt16      = 1 << 2
        public static let paths: UInt16       = 1 << 3
    }

    /// The capabilities this build actually implements, offered in our HELLO v2. Zero for B2: the
    /// handshake mechanism ships before any feature rides it (WANT/resume/etc. are later phases).
    /// Later phases OR their bit in here as the feature lands.
    public static let localCaps: UInt16 = 0

    public static let hello: UInt8 = 0x01
    public static let manifest: UInt8 = 0x02
    public static let fileBegin: UInt8 = 0x03
    public static let fileChunk: UInt8 = 0x04
    public static let fileEnd: UInt8 = 0x05
    public static let ack: UInt8 = 0x06       // reserved for a future bidirectional flow; unused
    public static let done: UInt8 = 0x07

    /// 4.0: a one-shot pairing message (PROTOCOL_v3 section 4.5). A connection whose first frame is
    /// PAIR carries exactly one sealed PAIR_REQ or PAIR_ACK and then closes; it never starts a
    /// session. Only sent to a peer advertising `pr=1`, so a 3.x listener never sees one.
    public static let pair: UInt8 = 0x08

    /// Largest PAIR payload. Both pairing messages are age files well under this.
    public static let maxPairPayload: Int = 16 * 1024

    /// 4.0: the receiver's answer to a sender it won't take (PROTOCOL_v3 section 9.3), in place of
    /// its HELLO. Payload `RPR1|<reason>`; the connection closes after it.
    public static let refuse: UInt8 = 0x09

    public static func refusePayload(_ reason: String) -> Data { Data("RPR1|\(reason)".utf8) }

    /// The reason in a REFUSE payload, or "unknown" if it isn't one.
    public static func refuseReason(_ payload: Data) -> String {
        let s = String(decoding: payload, as: UTF8.self)
        return s.hasPrefix("RPR1|") ? String(s.dropFirst(5)) : "unknown"
    }

    /// Largest payload accepted for any frame except MANIFEST (audit 2.1). The declared length is
    /// checked before anything is allocated. Senders emit FILE_CHUNK at 64 KiB, so 1 MiB leaves
    /// headroom without letting one frame become a memory hazard. Same value as Android.
    public static let maxFramePayload: Int = 1 << 20

    /// Largest MANIFEST payload. The manifest grows with the file count, so it gets its own,
    /// larger ceiling sized for `maxManifestEntries`.
    public static let maxManifestPayload: Int = 4 << 20

    /// Most files one manifest may list. Enforced by the session after decrypting it.
    public static let maxManifestEntries: Int = 10_000

    /// The payload ceiling for a frame of `type`.
    public static func maxPayload(for type: UInt8) -> Int {
        switch type {
        case manifest: return maxManifestPayload
        case pair: return maxPairPayload
        default: return maxFramePayload
        }
    }

    public struct Frame: Equatable {
        public let type: UInt8
        public let payload: Data
        public init(type: UInt8, payload: Data) {
            self.type = type
            self.payload = payload
        }
    }

    public struct Hello: Equatable {
        public let version: Int
        public let schemeId: UInt8
        public let deviceName: String
        public let recipientHandle: String
        /// Capability bitmask from a v2 HELLO; 0 for a v1 HELLO (which carries no caps tail).
        public let caps: UInt16
        /// The sender tag tail (section 9.1), or nil when the HELLO carries none.
        public let auth: HelloAuthTail?
        public init(version: Int, schemeId: UInt8, deviceName: String, recipientHandle: String, caps: UInt16 = 0,
                    auth: HelloAuthTail? = nil) {
            self.version = version
            self.schemeId = schemeId
            self.deviceName = deviceName
            self.recipientHandle = recipientHandle
            self.caps = caps
            self.auth = auth
        }
    }

    /// A HELLO sender tag as read: the time and tag, and the exact bytes they cover.
    public struct HelloAuthTail: Equatable, Sendable {
        public let timeMs: Int64
        public let tag: Data
        public let body: Data
        /// 1 for an `RPH1` tail (X25519 pair key), 2 for `RPH2` (the post-quantum pair key, 5.0).
        public var version: Int = 1
    }

    public enum WireError: Error, Equatable {
        case truncatedFrame(wanted: Int, got: Int)
        case helloTruncated
        /// The peer speaks a wire version this build does not: version 0 (nonsense) or one newer
        /// than `wireVersion`. Both builds keep working with peers on their own version; this is
        /// the clean refusal at the boundary.
        case unsupportedVersion(got: Int)
        case unexpectedType(UInt8)
        case unexpectedEOF
        case streamReadFailed
        case streamWriteFailed
        /// A frame declared (or tried to send) more payload than `maxPayload(for:)` allows.
        case frameTooLarge(length: Int, limit: Int)
    }

    // MARK: - Frames

    public static func writeFrame(_ out: ByteWriter, type: UInt8, payload: Data) throws {
        let limit = maxPayload(for: type)
        if payload.count > limit { throw WireError.frameTooLarge(length: payload.count, limit: limit) }
        try StreamIO.writeByte(out, type)
        try StreamIO.writeU32(out, payload.count)
        try StreamIO.writeAll(payload, to: out)
    }

    /// Read a frame, or nil at clean EOF (nothing left to read).
    public static func readFrame(_ input: ByteReader) throws -> Frame? {
        guard let t = try StreamIO.readByteOrEOF(input) else { return nil }
        let len = try StreamIO.readU32(input)
        // Check the declared length before readFully reserves capacity for it.
        let limit = maxPayload(for: t)
        if len < 0 || len > limit { throw WireError.frameTooLarge(length: len, limit: limit) }
        let payload = try StreamIO.readFully(input, maxLength: len)
        if payload.count != len {
            throw WireError.truncatedFrame(wanted: len, got: payload.count)
        }
        return Frame(type: t, payload: payload)
    }

    // MARK: - HELLO

    public static func writeHello(
        _ out: ByteWriter,
        schemeId: UInt8,
        deviceName: String,
        recipientHandle: String,
        authTail: ((Data) -> Data)? = nil
    ) throws {
        let name = Data(deviceName.utf8)
        let handle = Data(recipientHandle.utf8)
        var body = Data()
        body.append(UInt8(wireVersion & 0xff))
        body.append(schemeId)
        StreamIO.appendU16(&body, name.count)
        body.append(name)
        StreamIO.appendU16(&body, handle.count)
        body.append(handle)
        if let authTail { body.append(authTail(body)) }
        try writeFrame(out, type: hello, payload: body)
    }

    /// Write a v2 HELLO: the v1 body plus a `[u16 capsLen][caps]` tail (caps little-endian, byte 0
    /// first). Used only once both sides are known to speak v2 (peer advertised `mw >= 2`); a v1
    /// peer never sees this because negotiation keeps it on writeHello.
    public static func writeHelloV2(
        _ out: ByteWriter,
        schemeId: UInt8,
        deviceName: String,
        recipientHandle: String,
        caps: UInt16,
        authTail: ((Data) -> Data)? = nil
    ) throws {
        let name = Data(deviceName.utf8)
        let handle = Data(recipientHandle.utf8)
        var body = Data()
        body.append(UInt8(maxWireVersion & 0xff))
        body.append(schemeId)
        StreamIO.appendU16(&body, name.count)
        body.append(name)
        StreamIO.appendU16(&body, handle.count)
        body.append(handle)
        StreamIO.appendU16(&body, 2)                       // capsLen
        body.append(UInt8(caps & 0xff))                    // byte 0 (low)
        body.append(UInt8((caps >> 8) & 0xff))             // byte 1 (high)
        if let authTail { body.append(authTail(body)) }
        try writeFrame(out, type: hello, payload: body)
    }

    public static func readHello(_ input: ByteReader) throws -> Hello {
        guard let frame = try readFrame(input) else { throw WireError.helloTruncated }
        if frame.type != hello { throw WireError.unexpectedType(frame.type) }
        return try parseHello(frame.payload)
    }

    /// Parse a HELLO payload (the frame already read).
    public static func parseHello(_ payload: Data) throws -> Hello {
        // Re-base to a 0-indexed Data so the cursor arithmetic below is simple and safe.
        let p = Data(payload)
        var i = 0
        func u8() throws -> Int {
            if i >= p.count { throw WireError.helloTruncated }
            defer { i += 1 }
            return Int(p[i])
        }
        func u16() throws -> Int {
            let hi = try u8()
            let lo = try u8()
            return (hi << 8) | lo
        }
        func take(_ n: Int) throws -> Data {
            if i + n > p.count { throw WireError.helloTruncated }
            let sub = p.subdata(in: i..<(i + n))
            i += n
            return sub
        }

        let version = try u8()
        guard version >= 1 && version <= maxWireVersion else {
            throw WireError.unsupportedVersion(got: version)
        }
        let scheme = UInt8(try u8())
        let name = String(decoding: try take(try u16()), as: UTF8.self)
        let handle = String(decoding: try take(try u16()), as: UTF8.self)

        // v2+: a [u16 capsLen][caps] tail follows. Read leniently — parse the first two caps bytes
        // as the little-endian bitmask, ignore any beyond (that is the v3+ extension seam), and
        // tolerate the tail being absent. v1 HELLOs have no tail, so caps stays 0.
        var caps: UInt16 = 0
        if version >= 2, i + 2 <= p.count {
            let capsLen = try u16()
            let available = min(capsLen, p.count - i)
            if available >= 1 { caps = UInt16(p[p.startIndex + i]) }
            if available >= 2 { caps |= UInt16(p[p.startIndex + i + 1]) << 8 }
            i += available
        }

        // 4.0: a sender tag tail may follow (section 9.1). Anything else trailing stays ignored.
        var auth: HelloAuthTail?
        if p.count - i >= HelloAuth.tailBytes {
            let magic = p.subdata(in: i..<(i + 4))
            let tailVersion = magic == HelloAuth.magic ? 1 : (magic == HelloAuth.magicV2 ? 2 : 0)
            if tailVersion != 0 {
                var t: UInt64 = 0
                for k in 0..<8 { t = (t << 8) | UInt64(p[i + 4 + k]) }
                auth = HelloAuthTail(timeMs: Int64(bitPattern: t), tag: p.subdata(in: (i + 12)..<(i + 44)),
                                     body: p.subdata(in: 0..<i), version: tailVersion)
            }
        }
        return Hello(version: version, schemeId: scheme, deviceName: name, recipientHandle: handle, caps: caps, auth: auth)
    }
}

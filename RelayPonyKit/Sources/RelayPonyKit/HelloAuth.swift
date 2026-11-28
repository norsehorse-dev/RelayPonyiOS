//
//  HelloAuth.swift
//  RelayPonyKit
//
//  The HELLO sender tag (PROTOCOL_v3.md section 9.1):
//
//    tail = "RPH1" || u64be(timeMs) || HMAC(K("relaypony/hello/v1"), "RPH1" || u64be(timeMs) || body)
//
//  It proves the HELLO came from the holder of the handle it names, which only a paired device can
//  show to this one, since the key needs both devices' handles and one of their secrets. Twin of the
//  Android HelloAuth.
//

import Foundation
import CryptoKit

public enum HelloAuth {
    public static let info = Data("relaypony/hello/v1".utf8)
    public static let magic = Data("RPH1".utf8)
    /// Magic, u64 time, 32-byte tag.
    public static let tailBytes = 4 + 8 + 32
    /// How far the sender's clock may be from ours.
    public static let maxSkewMs: Int64 = 10 * 60 * 1000

    static func u64(_ v: Int64) -> Data {
        var be = UInt64(bitPattern: v).bigEndian
        return Data(bytes: &be, count: 8)
    }

    static func mac(_ key: SymmetricKey, timeMs: Int64, body: Data) -> Data {
        var input = magic
        input.append(u64(timeMs))
        input.append(body)
        return Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
    }

    /// The tail a sender with `myScalar`/`myHandle` appends to `body` for `peerHandle`.
    public static func tail(myScalar: Data, myHandle: String, peerHandle: String, body: Data, timeMs: Int64) throws -> Data {
        let key = try PairMessages.key(myScalar: myScalar, myHandle: myHandle, peerHandle: peerHandle, info: info)
        var t = magic
        t.append(u64(timeMs))
        t.append(mac(key, timeMs: timeMs, body: body))
        return t
    }

    /// A sender-side tail builder for `WireProtocol.writeHelloV2`. Builds nothing if the key fails.
    public static func signer(myScalar: Data, myHandle: String, peerHandle: String,
                              now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) })
        -> @Sendable (Data) -> Data {
        { body in (try? tail(myScalar: myScalar, myHandle: myHandle, peerHandle: peerHandle, body: body, timeMs: now())) ?? Data() }
    }

    /// True if `auth` proves `claimedHandle` sent the HELLO to this device, with a fresh time.
    public static func verify(myScalar: Data, myHandle: String, claimedHandle: String,
                              auth: WireProtocol.HelloAuthTail, nowMs: Int64) -> Bool {
        guard abs(nowMs - auth.timeMs) <= maxSkewMs,
              let key = try? PairMessages.key(myScalar: myScalar, myHandle: myHandle, peerHandle: claimedHandle, info: info)
        else { return false }
        let expected = mac(key, timeMs: auth.timeMs, body: auth.body)
        // Constant-time compare.
        guard expected.count == auth.tag.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected, auth.tag) { diff |= a ^ b }
        return diff == 0
    }
}

/// The receiver refused the transfer (section 9.3), or this side refused one.
public struct RefusedError: Error, Equatable {
    public let reason: String
    public let senderName: String
    public let senderHandle: String
    public init(reason: String, senderName: String = "", senderHandle: String = "") {
        self.reason = reason
        self.senderName = senderName
        self.senderHandle = senderHandle
    }
}

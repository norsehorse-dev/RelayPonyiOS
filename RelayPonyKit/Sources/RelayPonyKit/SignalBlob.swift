//
//  SignalBlob.swift
//  RelayPonyKit
//
//  A copyable, serverless carrier for one PonyDirect WAN signaling message. It mirrors the fields of
//  PonyDirect's PonyDirectSignal (kind + candidates + sessionNonce) plus the from/to age handles used
//  to route it, and serializes to a single QR/paste-friendly line in the same RP-prefixed, pipe-
//  delimited style as the pairing QrPayload. This is the "no rendezvous server" path: one device shows
//  the blob, the user sends it over any channel they already have, the peer pastes it in.
//
//      RPS1|<kind>|<from>|<to>|<sessionNonceHex>|<candidate,candidate,...>
//
//  sessionNonceHex is empty for ice; candidates carries the trickled ip:port for ice, the full list for
//  offer/answer. age1 handles and ip:port candidates contain neither '|' nor ',', so no escaping is
//  needed. The mapping to/from PonyDirectSignal lives in the PonyDirectSignaling conformer, so this
//  type has no dependency on the PonyDirect library and byte-matches the Kotlin SignalBlob by vector.
//

import Foundation

public struct SignalBlob: Equatable {

    public enum Kind: String { case offer, answer, ice }

    public static let prefix = "RPS1"

    public let kind: Kind
    public let from: String
    public let to: String
    public let sessionNonce: Data?
    public let candidates: [String]

    public init(kind: Kind, from: String, to: String, sessionNonce: Data? = nil, candidates: [String] = []) {
        self.kind = kind
        self.from = from
        self.to = to
        self.sessionNonce = sessionNonce
        self.candidates = candidates
    }

    public enum BlobError: Error, Equatable { case malformed(String) }

    public func encode() -> String {
        let nonceHex = sessionNonce.map { SignalBlob.hex($0) } ?? ""
        let cands = candidates.joined(separator: ",")
        return [SignalBlob.prefix, kind.rawValue, from, to, nonceHex, cands].joined(separator: "|")
    }

    public static func decode(_ text: String) throws -> SignalBlob {
        let parts = text.components(separatedBy: "|")
        guard parts.count == 6 else { throw BlobError.malformed("expected 6 fields") }
        guard parts[0] == prefix else { throw BlobError.malformed("not an \(prefix) blob") }
        guard let kind = Kind(rawValue: parts[1]) else { throw BlobError.malformed("bad kind") }
        let from = parts[2], to = parts[3]
        guard !from.isEmpty, !to.isEmpty else { throw BlobError.malformed("empty handle") }
        let nonce = parts[4].isEmpty ? nil : try unhex(parts[4])
        let candidates = parts[5].isEmpty ? [] : parts[5].components(separatedBy: ",")
        return SignalBlob(kind: kind, from: from, to: to, sessionNonce: nonce, candidates: candidates)
    }

    // MARK: - hex

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ s: String) throws -> Data {
        guard s.count % 2 == 0 else { throw BlobError.malformed("odd hex length") }
        var out = Data(capacity: s.count / 2)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { throw BlobError.malformed("bad hex") }
            out.append(b)
            i = j
        }
        return out
    }
}

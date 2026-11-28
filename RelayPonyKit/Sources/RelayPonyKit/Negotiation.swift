//
//  Negotiation.swift
//  RelayPonyKit
//
//  Wire-version and capability negotiation (B2). Pure functions so the four-way matrix (v1/v2
//  sender x v1/v2 receiver) is exhaustively unit-testable without any transport. Mirrors the
//  Android WireNegotiation so the two implementations agree by construction.
//
//  The rule (PROTOCOL_v2_draft.md §2): a build advertises the highest version it speaks as `mw`,
//  and the sender speaks min(its own max, the peer's advertised max), floored at 1. Effective
//  capabilities are the bitwise AND of the two HELLOs' capability masks — a feature is on only if
//  both sides offer it.
//

import Foundation

public enum Negotiation {

    /// The wire version to speak with a peer, given our maximum and the peer's advertised maximum.
    /// Floored at 1 so a garbage advertisement can never drop us below the frozen v1 monologue.
    public static func version(localMax: Int, peerMax: Int) -> Int {
        max(1, min(localMax, peerMax))
    }

    /// Effective capabilities for a session: on only where both sides offer the bit.
    public static func effectiveCaps(_ local: UInt16, _ peer: UInt16) -> UInt16 {
        local & peer
    }
}

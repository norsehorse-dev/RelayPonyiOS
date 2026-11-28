# PonyDirect WAN for RelayPony — concrete spec

Follows `PONYDIRECT_WAN_EXPLORATION.md`. Two parts, matching the two things the exploration said
were the actual work:

- **Part A** — the per-peer key provider and a WAN spike you can build and run this week, over
  out-of-band signaling, with no RelayPony server. This proves the path works for this app.
- **Part B** — the streaming mode that would have to land in PonyDirect before WAN can move real
  files. This is the design sketch, not a weekend job.

Part A is small and high-confidence. Part B is the project. Build A first; it tells you whether B
is worth it.

---

# Part A — key provider and the WAN spike

## A1. Per-peer key derivation

PonyDirect needs one stable 32-byte key `K` per peer, identical on both sides, used only for its
handshake and datagram MACs. RelayPony already has everything to produce it: this device's age
X25519 secret, and the peer's age X25519 public key (its pinned `age1...` handle). The derivation
is ECDH then HKDF, salted with the two handles so it is stable and symmetric.

```
K = HKDF-SHA256(
      ikm  = X25519(myAgeScalar, peerAgePublic),          // 32-byte DH shared secret
      salt = sortedHandles[0] || 0x00 || sortedHandles[1], // same input shape as the SAS code
      info = "relaypony/ponydirect/peerkey/v1",
      len  = 32)
```

Sort the two `age1...` handle strings before building the salt, exactly as `Sas.code` already
does, so both devices compute the same `K` regardless of who initiates. Reject a zero shared
secret (low-order point), the same guard age already applies.

### Android (real code, primitives already in agepony-core)

`X25519Crypto.keyExchange` and `HKDF.derive` exist today in `com.agepony.core.crypto`.

```kotlin
package com.relaypony.transport.wan   // or wherever the WAN transport lands

import com.agepony.core.bech32.Bech32
import com.agepony.core.crypto.HKDF
import com.agepony.core.crypto.X25519Crypto

object PeerKey {
    private const val INFO = "relaypony/ponydirect/peerkey/v1"

    /**
     * @param myAgeScalar   this device's 32-byte X25519 secret (the age identity private key)
     * @param myHandle      this device's age1... recipient handle
     * @param peerHandle    the peer's pinned age1... recipient handle
     */
    fun derive(myAgeScalar: ByteArray, myHandle: String, peerHandle: String): ByteArray {
        val (hrp, peerPub) = Bech32.decode(peerHandle)
        require(hrp == "age" && peerPub.size == 32) { "peer handle is not an age1 public key" }

        val shared = X25519Crypto.keyExchange(myAgeScalar, peerPub)
        require(!shared.all { it == 0.toByte() }) { "zero shared secret (low-order point)" }

        val lo = minOf(myHandle, peerHandle)
        val hi = maxOf(myHandle, peerHandle)
        val salt = lo.toByteArray() + byteArrayOf(0) + hi.toByteArray()
        return HKDF.derive(shared, salt, INFO.toByteArray(), 32)
    }
}
```

`myAgeScalar` is the same 32 bytes the app already loads into `X25519Identity(privateKey)`.

### iOS (CryptoKit, no new dependency)

The age scalar is a raw 32-byte X25519 private key and the handle decodes to a raw 32-byte public
key, so CryptoKit does the whole thing natively. `sharedSecret.hkdfDerivedSymmetricKey` runs the
same HKDF-SHA256 over the raw DH output, so it is byte-identical to the Android path (prove it
with a shared test vector, same as every other twin).

```swift
import CryptoKit
import Foundation

enum PeerKey {
    static let info = Data("relaypony/ponydirect/peerkey/v1".utf8)

    /// - myAgeScalar: this device's 32-byte X25519 secret (raw age identity private key)
    /// - peerAgePublic: the peer's 32-byte X25519 public key (raw, from its age1 handle)
    static func derive(myAgeScalar: Data, myHandle: String, peerHandle: String,
                       peerAgePublic: Data) throws -> SymmetricKey {
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: myAgeScalar)
        let pub  = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerAgePublic)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)

        let lo = min(myHandle, peerHandle), hi = max(myHandle, peerHandle)
        var salt = Data(lo.utf8); salt.append(0); salt.append(Data(hi.utf8))

        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                              sharedInfo: info, outputByteCount: 32)
    }
}
```

**The one integration point to confirm:** how AgePonyCore hands over the raw 32-byte scalar for
this device and the raw 32-byte public for a pinned handle. Android's `X25519Crypto` and `Bech32`
already expose both. On iOS, `X25519Identity` wraps the same bytes; if it does not already expose
a raw accessor, add one (the value is the `AGE-SECRET-KEY-1...` payload for the scalar, and the
`age1...` bech32 payload for the peer public). No new secret is created or stored either way.

`PonyDirectKeyProvider` then just returns `derive(...)` for the requested peer. That is the whole
key half of the integration.

## A2. Out-of-band signaling (no server)

For the spike, do not build a rendezvous. Make `PonyDirectSignaling` serialize to a copy-paste
blob and accept one back. PonyDirect's offer/answer carry a candidate list plus a 16-byte session
nonce; wrap that in JSON and base64 it so a human can move it over any channel they already have.

```
Blob (base64 of JSON):
{
  "v": 1,
  "role": "offer" | "answer",
  "from": "age1<sender handle>",
  "to":   "age1<recipient handle>",
  "sn":   "<base64 16-byte session nonce>",
  "cand": ["192.168.1.14:51820", "71.8.78.92:24170"]   // host + STUN-reflexive
}
```

Flow, two manual hops:

1. A taps a paired peer, "connect over the internet." A gathers candidates (host addresses plus
   one STUN Binding to learn its reflexive `ip:port`), builds the **offer** blob, shows it as
   text and a share button.
2. A sends the blob to B by whatever they like (they are about to trade a file, so they are in
   contact). B pastes it in, which imports A's candidates and session nonce, then B gathers its
   own and produces the **answer** blob and sends it back.
3. A pastes B's answer. Both sides now hold each other's candidates and the same session nonce,
   and PonyDirect punches.

The timing constraint is real and worth stating in the spike's own testing doc: a STUN-learned
port stays open only as long as the NAT mapping lives (tens of seconds to a couple of minutes with
no traffic), so the two hops have to complete inside that window. PonyDirect's offer-retry and
self-heal timers keep re-punching for as long as WAN is on, which absorbs a slow human round trip
better than raw WebRTC signaling would, but do not walk away between hops.

## A3. STUN

Reuse `ponystun`. It is app-agnostic (plain RFC 5389 Binding, no logging, metadata only), and one
is already live at `api.carrierpony.com:3478`. Point the spike there. It never sees a RelayPony
file or key, only the reflexive `ip:port` of whoever asks. For shipping you would give RelayPony
its own STUN host (or a config field) rather than borrow CarrierPony's, but for proving the path
the existing one is fine. This is the one piece of infrastructure the spike touches, and it is
STUN only, not a rendezvous and not a relay.

## A4. Wire it up and what "done" means

- Build `PonyDirectKeyProvider` from A1, the paste-blob `PonyDirectSignaling` from A2, and a sink
  that hands received bytes to the existing receive path.
- Bring up the PonyDirect WAN path (`PonyDirectWan` / `PonyDirectWanPath`) with those three. The
  side with the smaller handle offers, the other auto-answers, same rule CarrierPony uses.
- **Send a small file, under 256 KB, for the spike.** That fits PonyDirect's existing message ARQ
  as a single message, so you are testing only "does the authenticated path come up and carry this
  app's bytes," not the bulk-transfer problem. Keeping the spike under the cap is the whole point:
  it isolates Part A from Part B.
- Add the WAN path as a distinct transport alongside the LAN one, do not fork the session.

**Spike success:** two RelayPony devices, each having pinned the other, on two different
non-cellular Wi-Fis (cone NAT, so it can punch), open a direct path over the internet and move one
small age-encrypted file that decrypts on the far side, with no RelayPony server in the loop
(STUN only). If that works, the path is proven for this app and Part B is the remaining question.

Test on two Wi-Fis, not cellular: carrier-grade symmetric NAT will not punch with no TURN, and
that is a property of the network, not a bug to chase (we saw it in CarrierPony's own
cellular-vs-wifi test).

---

# Part B — a streaming mode for PonyDirect

The spike proves the path but sends a toy file. RelayPony's real payloads are large and its
session assumes a reliable ordered byte stream (the `ByteReader`/`ByteWriter` seam on iOS, the
socket streams on Android). PonyDirect's WAN side today is a 256 KB message ARQ with no congestion
control. To carry files you add a streaming layer to PonyDirect that turns the punched UDP socket
into a reliable, ordered, full-duplex byte stream. It lands in the shared library so both apps get
it, and it stays pure-source so F-Droid still builds it.

Full-duplex matters: RelayPony's session already talks back over a reverse channel (HELLO_ACK
today, WANT/ACK in v2), so the stream must carry both directions, like TCP, not one-way like the
message ARQ.

## B1. Frames

New datagram types over the existing one-byte-type codec (message ARQ keeps `0x14`/`0x15` for
CarrierPony; streaming adds `0x16`–`0x19`). Sequence numbers are **byte offsets**, 8 bytes, so
multi-gigabyte transfers never wrap and a resumed transfer can name an exact offset. All integers
big-endian, payload capped at 1024 bytes to stay under the safe MTU already verified for the punch
datagrams. Every frame is HMAC-tagged with the per-peer key `K`, same discipline as the rest of
the wire, under new labels.

```
0x16 SDATA  session_nonce(16) | seq(8) | len(2) | payload(len) | tag(32)
0x17 SACK   session_nonce(16) | cum_ack(8) | rwnd(4) | nblk(1) | nblk×[start(8) end(8)] | tag(32)
0x18 SFIN   session_nonce(16) | final_seq(8) | tag(32)
0x19 SRST   session_nonce(16) | tag(32)

SDATA.tag = HMAC(K, "ponydirect/stream-data/v1" || session_nonce || seq || len || payload)
SACK.tag  = HMAC(K, "ponydirect/stream-ack/v1"  || session_nonce || cum_ack || rwnd || blocks)
SFIN.tag  = HMAC(K, "ponydirect/stream-fin/v1"  || session_nonce || final_seq)
SRST.tag  = HMAC(K, "ponydirect/stream-rst/v1"  || session_nonce)
```

- `cum_ack` is the next byte offset the receiver expects (everything below is in order).
- SACK blocks name received-but-not-contiguous ranges so the sender retransmits only real gaps,
  not everything after a loss.
- `rwnd` is the receiver's free buffer in bytes: flow control, so a slow disk cannot be flooded.
- SFIN/SRST are clean close and abort. Each direction FINs its own send half.

## B2. Reliability

Standard sliding-window ARQ, nothing exotic, all of it well-trodden so the two twins can be held
at parity with test vectors:

- Sender keeps unacked bytes in a window, retransmits a gap on either a duplicate-SACK signal
  (fast retransmit) or an RTO firing.
- RTO from an RFC 6298 style estimator (SRTT and RTTVAR off SACK timing, a sane minimum, and
  exponential backoff on repeated loss).
- Receiver buffers out-of-order data up to `rwnd`, delivers in order to the app, and re-SACKs on a
  duplicate so a lost ACK self-corrects.

## B3. Congestion control (the part that needs care)

This is the one piece that is not boilerplate, and it is where a naive implementation hurts the
user's network. Two honest options:

- **Ship v1 with classic AIMD** (slow start into congestion avoidance, loss detected by SACK gap
  or RTO, multiplicative decrease), plus **pacing** so a window is spread across the RTT instead
  of sent as a burst. This is the best-understood controller, the easiest to get correct, and the
  easiest to test for byte-and-behavior parity across Swift and Kotlin. Recommended starting
  point.
- **Move to a delay-based controller later** (the LEDBAT idea µTP uses), which yields to the
  user's other traffic by backing off on rising one-way delay rather than only on loss. This suits
  a considerate file-transfer app better, but it is more complex, has known latecomer-fairness
  quirks, and is harder to keep identical across two implementations. Worth doing as a second
  pass, not first.

Keep the congestion window in bytes, bounded by the advertised `rwnd`. Start simple and correct;
refine once real transfers over real links show what actually happens.

## B4. The seam

Expose the stream as exactly the contract RelayPony's session already speaks, so the session,
manifest, WANT/ACK, and resume logic run over WAN unchanged:

- iOS: a `PonyDirectStream` that conforms to `ByteReader`/`ByteWriter` with blocking
  `read`/`write`, the same shape `NWConnectionTransport` already presents.
- Android: a `PonyDirectStream` exposing an `InputStream`/`OutputStream` pair, the same shape
  `SocketTransfer` already consumes.

Adapt the transport to the session, never the session to the transport. If the stream presents
the byte-stream contract, the WAN transport becomes a peer of the LAN one and nothing above it
changes.

## B5. Two things it gives you for free

- **Resume.** Because the sequence space is byte offsets, RelayPony's planned resume (WANT with a
  per-file offset) lines up with the stream: reopen and start at the agreed offset. The two
  designs reinforce each other.
- **CarrierPony too.** A real stream lets CarrierPony carry large attachments over the same path
  instead of falling back to the relay for anything over 256 KB. The work is shared, like the rest
  of PonyDirect.

## B6. No relay fallback

Unlike CarrierPony, RelayPony has nowhere to fall back to. A stream that stalls past its deadline
fails the transfer, and the UI has to say so honestly ("couldn't keep a direct link, try the same
network or the hotspot bridge") rather than pretend. WAN direct is the bonus path that works on
cone NATs; LAN and the planned hotspot bridge stay the workhorses.

## B7. Testing

Same culture as the rest of PonyDirect: a Python reference for byte-parity on all four new frames,
deterministic codec unit tests both platforms, then a loss-and-reorder UDP simulator to exercise
the window, SACK recovery, RTO, flow control, and the congestion controller before any of it
touches a real punched path. Build the controller against the simulator first; real networks are
for confirmation, not for finding your first bug.

---

## Sequencing

1. Part A key provider and paste-blob spike, small file, two Wi-Fis. Days, not weeks. Proves the
   path for this app with no server.
2. Decide, from what the spike feels like, whether WAN direct is worth Part B.
3. If yes, build the streaming layer in PonyDirect against a simulator (B1, B2, then B3 AIMD
   first), expose the seam (B4), and only then run RelayPony's real session over it.
4. The rendezvous question (`PONYDIRECT_WAN_EXPLORATION.md`, Problem 2) stays a separate,
   later product call. Manual signaling ships zero infrastructure; "your own devices anywhere" is
   the most defensible first real feature; a metadata rendezvous is the deliberate line-crossing
   decision, if ever.

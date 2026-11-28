# RelayPony Wire Protocol, Version 2 — DRAFT

Status: **draft for review** (Track B0 of `V2_PLAN.md`). Destined for the RelayPonyCore repo as
the successor to PROTOCOL.md's v1 text once reviewed. Nothing here is frozen until it lands
there; the point of writing it first is to find the mistakes in prose instead of in two
codebases and a fleet.

Version 1 remains authoritative for all shipping builds. Two current-code facts this draft
builds on, both now pinned by tests on both platforms (iOS phase 16, Android wire-v2 prep):
HELLO parsers ignore trailing payload bytes, and manifest decoders ignore unknown JSON keys.
Version 2 is designed to spend those two tolerances, once, to make every later change
negotiable at runtime.

---

## 1. Framing (unchanged from v1)

Every frame: `[1 byte type][4 byte big-endian uint32 length][length bytes payload]`.

| Type | Value | v1 | v2 |
|---|---|---|---|
| HELLO | 0x01 | sender → receiver | both directions (handshake) |
| MANIFEST | 0x02 | sender → receiver | unchanged; entries gain fields |
| FILE_BEGIN | 0x03 | empty payload | payload gains id + offset (§6) |
| FILE_CHUNK | 0x04 | unchanged | unchanged |
| FILE_END | 0x05 | empty payload | unchanged (empty) |
| ACK | 0x06 | reserved, unused | receiver → sender, per file (§7) |
| DONE | 0x07 | sender → receiver | unchanged |
| WANT | 0x08 | — | receiver → sender, once (§5) |

Length caps, byte order, and the scheme-tagged opacity of encrypted payloads are exactly v1.
`schemeId` continues to name the cipher (0x01 = age / X25519); v2 changes nothing about crypto.

## 2. Version discovery and negotiation

A build advertises the **highest wire version it speaks** in its discovery TXT record under the
key `mw` (alongside the existing `name` and `rcpt`). Absent or malformed values parse as 1.
The advertisement MUST equal the implementation's real maximum — advertising a version you
cannot answer is the one unrecoverable deployment mistake this design has (a v2 sender will
wait on your answering HELLO).

The sender speaks `min(its own max, peer's advertised mw)`:

- Result 1 → the exact v1 monologue, byte-identical to today. This is also the mandatory
  fallback whenever the TXT record is missing, e.g. on transports without mDNS.
- Result ≥2 → the v2 session of §3.

The TXT record is unauthenticated and merely a hint; the HELLO exchange is the truth. A peer
that advertised 2 but opens with a v1 HELLO gets a v1 session (hint was stale, e.g. cached mDNS
from an app downgrade). A peer that advertised 1 (or nothing) must never be sent a v2 opening.
Every implementation MUST enforce the HELLO version byte on read: outside `1...max` → clean
error naming both versions.

**Downgrade honesty.** An attacker who strips `mw` forces v1. Confidentiality is unaffected
(age end to end either way); what is lost is v2 features, notably receive approval. Receivers
for whom approval is a hard requirement MAY offer a strict mode that declines v1 sessions; it
ships off by default.

## 3. The v2 session

    sender                                    receiver
    HELLO v2 (+caps)                  ─────▶
                                      ◀─────  HELLO v2 (+caps)
    MANIFEST (entries: +id, +sha256,  ─────▶
              +enc, +path?)
                                      ◀─────  WANT { id → offset, omissions }
    for each WANTed file, in manifest order:
      FILE_BEGIN { id, offset }       ─────▶
      FILE_CHUNK *                    ─────▶
      FILE_END                        ─────▶
                                      ◀─────  ACK { id, ok, reason? }
    DONE                              ─────▶

Effective feature set = bitwise AND of the two HELLOs' capability masks. Any feature the AND
turns off degrades per its section below; a missing capability is never an error. Timeouts: a
sender that opened with v2 and receives no answering HELLO within its transport deadline fails
the session — it MUST NOT silently fall back to a v1 monologue mid-connection (reconnect and
speak v1 only if the peer's advertisement changed).

## 4. HELLO v2

    [1 byte version = 2]
    [1 byte schemeId]
    [2 byte u16 nameLen][name UTF-8]
    [2 byte u16 handleLen][handle UTF-8]
    [2 byte u16 capsLen][caps bytes]        ← new in v2

`caps` is a little-endian bitmask read byte 0 first, bit 0 first. Registry, frozen for the 2.0
release (new features take new bits, never new versions):

| Bit | Capability | Gates |
|---|---|---|
| 0 | `want-ack-flow` | WANT frame, per-file ACK, receive approval, dedupe |
| 1 | `resume` | offsets in WANT and FILE_BEGIN, spool/pending retention |
| 2 | `sha256` | sha256 in manifest entries, verified ACKs, dedupe-by-hash |
| 3 | `paths` | the `path` manifest field (folder transfers) |

All other bits reserved; unknown bits MUST be ignored. `resume` and `sha256` are meaningful
only when bit 0 is also set; `resume` without `sha256` is legal (offset resume, unverified).
Receivers answer with their own HELLO v2 of the same layout. Trailing bytes after `caps`
remain reserved-and-ignored, preserving the extension seam for v3.

## 5. MANIFEST v2 and WANT

The MANIFEST payload remains an age-encrypted JSON object `{"files":[ … ]}` encrypted to the
receiver's handle. Entries keep `name`, `size` (plaintext bytes), `mime`, and gain:

```json
{
  "name": "IMG_2041.mov",
  "size": 2147483648,
  "mime": "video/quicktime",
  "id":   "0011223344556677",
  "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
  "enc":  "8899aabbccddeeff",
  "path": "trip/day-2/IMG_2041.mov"
}
```

- `id` — 16 lowercase hex chars, random, stable for the life of one *staged transfer* (across
  resume attempts). Uniqueness scope is the transfer.
- `sha256` — lowercase hex of the **plaintext**. Requires `sha256`.
- `enc` — 16 lowercase hex chars naming one *encryption run*. Regenerated whenever the file is
  re-encrypted. Requires `resume`.
- `path` — optional relative path, `/`-separated. Requires `paths`. Rules in §8.

**WANT** (requires `want-ack-flow`): sent once by the receiver after decrypting the manifest.
The payload is age-encrypted JSON **to the sender's handle** — the receiver knows it from the
sender's HELLO, so metadata symmetry holds in both directions and a network observer learns
nothing about selections.

```json
{ "want": [ { "id": "0011223344556677", "offset": 0 } ] }
```

- An entry with `offset: 0` requests the file from the start.
- An entry with `offset: N` requests the ciphertext from byte N (§6).
- A manifest id absent from `want` is **skipped**: user declined it, or dedupe (receiver holds
  a file with the same `sha256`). The sender MUST NOT send skipped files and SHOULD surface
  per-file skip reasons only from its own UI knowledge (the wire does not distinguish decline
  from dedupe, deliberately).
- An empty `want` array is a polite full decline; the sender proceeds directly to DONE.

Senders send wanted files in manifest order, skipping omissions. Receivers MUST tolerate the
sender also skipping a wanted file (it may have vanished from disk); the session stays valid.

## 6. Resume

Resume operates on **ciphertext offsets** — no crypto surgery, only file positioning. age
encryption is randomized per run, so an offset is only meaningful against the exact bytes of
one run; that is what `enc` pins:

- Senders that support `resume` keep each staged file's ciphertext (its "pending" file) until
  that file is ACKed ok, surviving process restarts.
- Receivers that support `resume` keep a failed file's partial ciphertext spool keyed by
  `(id, enc)` with its byte count.
- On a later manifest: if an entry's `(id, enc)` matches a spool, WANT `offset = spooled
  bytes`; if `enc` differs (sender re-encrypted; old pending lost), the spool is discarded and
  `offset = 0`.
- FILE_BEGIN, when `resume` is negotiated, carries:

      [2 byte u16 idLen][id UTF-8][8 byte u64 big-endian offset]

  and the file body that follows is the ciphertext from that offset. Without `resume` the
  FILE_BEGIN payload remains empty, exactly v1, and receivers MUST accept both forms according
  to the negotiated caps. A sender MUST send the offset the receiver asked for or 0 (falling
  back to a full send is always legal); a receiver MUST verify the FILE_BEGIN offset equals
  what it requested for that id and otherwise treat the file as offset 0 with a fresh spool.

## 7. ACK

After FILE_END, the receiver finalizes the file: with `resume`, the spool is complete; it
decrypts to plaintext; with `sha256`, it verifies the manifest hash. Then it sends ACK —
age-encrypted JSON to the sender's handle:

```json
{ "id": "0011223344556677", "ok": true }
{ "id": "0011223344556677", "ok": false, "reason": "hash-mismatch" }
```

`reason` is a short machine token (`hash-mismatch`, `write-failed`, `decrypt-failed`); senders
show it, delete pending ciphertext only on `ok: true`, and may re-offer failed files in a new
session. The sender's "delivered" UI state SHOULD mean "ACKed ok", not "bytes flushed".

## 8. Path safety (normative for every implementation, including future non-Apple/Android ones)

A receiver processing `path` MUST reject the entry (skip it in WANT, or fail it in ACK with
`reason: "bad-path"` if discovered late) when any of these hold after NFC normalization:

1. absolute (leading `/`), or containing a drive/scheme prefix (`C:`, `file:`)
2. any component equal to `.` or `..`
3. any backslash, NUL, or other code point below U+0020
4. any component longer than 255 UTF-8 bytes, or total path longer than 4096 bytes
5. empty components (`a//b`) or an empty path

Surviving paths are then passed component-wise through the platform's `FileNames.sanitize`,
and files are created only beneath the receiver's inbox root, under one subdirectory per
transfer. The conformance vectors include a gauntlet of must-reject paths (§10).

## 9. Compatibility matrix

| Sender \ Receiver | v1 build | v2 build |
|---|---|---|
| **v1 build** | v1, unchanged | receiver sees HELLO v1 → answers nothing → v1 monologue |
| **v2 build** | no/low `mw` → speaks pure v1 | full v2 |

Permanent regression demands: the v1 leg is CI forever on both platforms; a v2 implementation
MUST byte-produce v1 sessions identical to a real v1 build (there is no "v1.5").

## 10. Conformance vectors (normative examples)

Hand-checkable hex; test suites on both platforms consume these.

**V-1: HELLO v1**, scheme 0x01, name `"A"`, handle `"h"`:

    01 00 00 00 08  01 01 00 01 41 00 01 68

**V-2: HELLO v2**, same identity, caps = bits 0 and 1 set, capsLen 2 (`03 00`):

    01 00 00 00 0C  02 01 00 01 41 00 01 68 00 02 03 00

**V-3: HELLO v2 with trailing reserved bytes** — as V-2 with `AA BB` appended (payload length
0x0E). Parsers at max-version 2 MUST accept and ignore the tail.

**V-4: FILE_BEGIN with resume**, id `"0011223344556677"`, offset 1 MiB (0x100000):

    03 00 00 00 1A  00 10 30 30 31 31 32 32 33 33 34 34 35 35 36 36 37 37
                    00 00 00 00 00 10 00 00

**V-5: WANT plaintext** (the JSON before encryption; canonical form has no added whitespace):

    {"want":[{"id":"0011223344556677","offset":0}]}

**V-6: ACK plaintext**: `{"id":"0011223344556677","ok":true}`

**V-7: path gauntlet — all MUST be rejected:**
`/etc/passwd` · `../x` · `a/../../x` · `a/./b` · `a\\b` · `a//b` · `` (empty) ·
`a/` + 256 × `b` (overlong component) · `con:` style prefixes · any path containing U+0000.

**V-8: path gauntlet — all MUST be accepted (post-sanitize):**
`a.txt` · `trip/day-2/IMG_2041.mov` · `ünïcode/фото.jpg`.

## 11. Open review questions

1. WANT as new type 0x08 vs overloading 0x06 both directions — this draft says new type;
   confirm against Android's frame-dispatch ergonomics before freezing.
2. Should ACK also close the *session* (replacing DONE) when it acks the last file? Draft
   keeps DONE for v1 symmetry.
3. Does WANT need a `maxConcurrent`/flow-control field for a future parallel-stream cap, or is
   a reserved caps bit enough? Draft: caps bit later.
4. Canonical JSON: this draft does not require key ordering (decoders are tolerant); vectors
   V-5/V-6 are byte-exact only for encoders that choose the shown form. Decide whether to
   freeze canonical encoding for cross-implementation hash/debug tooling.

---

*Process note: review happens in RelayPonyCore in the open. Both platform test suites gain a
`ProtocolV2VectorTests` that parses this file's §10 vectors verbatim, so the spec and the code
cannot drift apart silently. The Go implementation, when it starts, implements from this
document alone — that is the conformance proof.*

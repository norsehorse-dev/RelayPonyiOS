# RelayPony for iOS

Encrypted device-to-device file transfer for iPhone and iPad. Pair two devices once, then send photos, videos, documents, folders and text between them. Nearby devices connect directly over Wi-Fi; devices on different networks connect over the internet, directly when they can and through a relay that only sees ciphertext when they can't. No account, no cloud storage, and everything is end-to-end encrypted with [age](https://age-encryption.org).

It is free and open source, with no ads and no tracking. [RelayPony for Android](https://github.com/norsehorse-dev/RelayPonyAndroid) speaks the same protocol, so the two send to each other.

Website: https://relaypony.app

App Store: https://apps.apple.com/us/app/relaypony-file-transfer/id6785085525

## How it works

1. **Pair once.** One device shows a QR code and the other scans it, or one shows a short word code (like `47-lantern-orbit-maple`) and the other types it in. Both devices confirm, and each pins the other's key.
2. **Send.** Pick what to send, or share into RelayPony from another app, then tap a paired device. RelayPony picks the route: nearby and direct on the same Wi-Fi, otherwise over the internet.
3. **Receive.** Receiving is automatic while the app is open. Only paired devices can send to you; anyone else is turned away and listed under Received.

## Features

- **End-to-end encryption** with age. The relay never sees file contents or names.
- **Post-quantum pairing.** Every device has a hybrid ML-KEM-768 and X25519 key next to its age key. Two paired devices on RelayPony 5 exchange those keys by themselves, with no re-pairing. After that, files are encrypted to the hybrid key, and the keys behind the HELLO tag, the signaling and the internet streams all depend on it. Advanced has a "Require post-quantum" switch for people who want nothing less.
- **QR code and word-code pairing.** Word codes use a PAKE (SPAKE2, in the shared Rust core [RelayPonyPake](https://github.com/norsehorse-dev/RelayPonyPake)) so a short code is safe to read aloud.
- **Paired-only receive.** Every send starts with a HELLO tagged with a key only the two paired devices can derive.
- **Over the internet** through PonyDirect: a direct connection when the networks allow it, a relay fallback when they don't. The relay is [self-hostable](https://github.com/norsehorse-dev/RelayPony-Relay).
- **Local network only.** One switch in Settings stops every relay and internet connection the app makes.
- **Nicknames and search** for paired devices. A nickname stays on your device.
- **Group send** to several paired devices at once, with per-device status.
- **Share extension**, so any app's share sheet can hand files to RelayPony.
- **Unpair** from Settings; the other device is told and forgets this one too.
- **Identity backup** and address book export, protected by a passphrase.
- **Seven languages**: English, हिन्दी, Español, Deutsch, Français, 日本語, Português (BR), switchable in the app.

The wire protocol is specified in [`PROTOCOL_v3.md`](PROTOCOL_v3.md) and [`PROTOCOL_v4.md`](PROTOCOL_v4.md), which covers what 5.0 adds and removes. Cross-platform test vectors are in `vectors/`. The internet transport is described in [`PONYDIRECT_WAN_SPEC.md`](PONYDIRECT_WAN_SPEC.md).

## Compatibility

- **RelayPony 4.x** devices pair and transfer with 5.0 as before, on the 4.x encryption. The pairing turns post-quantum once both sides are on 5.
- **RelayPony 3** is no longer supported. Its pairing codes are refused and its devices can't send to a 5.0 device. Update both sides.
- **Self-hosted relays** need RelayPony-Relay 2.0 or newer. On a 1.x relay, 5.0 still pairs and transfers on the same network, and says so when an internet transfer is tried.
- A pairing made on RelayPony 3 that was never used over the internet on 4.x has no relay inbox on record. It keeps working on the same network. To send over the internet, pair the two devices again.

What post-quantum covers and what it doesn't is spelled out in section 7 of the v4 document. The pairing step itself still rests on X25519, so the names and inbox ids exchanged at pairing are not protected against a future quantum computer. File contents and names sent over a post-quantum pairing are.

## Project layout

- **`App`**: the SwiftUI app.
- **`RelayPonyShareExtension`**: the share sheet extension, which hands files to the app.
- **`RelayPonyKit`**: a Swift package with the wire protocol, sessions and transfers, pairing, the trust store, relay routing and the internet transfer engine, plus its tests.
- **`vectors`**: test vectors shared with the Android app.
- **`fastlane`**: App Store listing text and screenshots.

## Building

RelayPonyKit uses two sibling Swift packages by relative path and one Rust core. Check them out next to this repository:

```
Apps/
  RelayPonyiOS/     this repository
  AgePony/          the age implementation (AgePonyCore)
  PonyDirect/       the internet transport
  RelayPonyPake/    the word-code pairing core (Rust)
```

Then build the pairing core once, and again whenever RelayPonyPake changes. It needs rustup and the Xcode command line tools:

```
bash scripts/build-pake.sh
```

The script looks for RelayPonyPake at `~/Apps/RelayPonyPake`; set `RELAYPONY_PAKE` to point somewhere else. It writes an XCFramework and Swift bindings into `RelayPonyKit`, both gitignored.

Open `RelayPony.xcodeproj` in Xcode, set your own development team on both targets, and build. The deployment target is iOS 17.6.

To run the package tests on a Mac:

```
cd RelayPonyKit
swift test
```

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

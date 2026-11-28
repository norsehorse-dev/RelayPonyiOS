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

- **End-to-end encryption** with age (X25519). The relay never sees file contents or names.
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

The wire protocol is specified in [`PROTOCOL_v3.md`](PROTOCOL_v3.md), with cross-platform test vectors in `vectors/`. The internet transport is described in [`PONYDIRECT_WAN_SPEC.md`](PONYDIRECT_WAN_SPEC.md).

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

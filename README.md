# Vernam for iOS

Vernam is an open-source Signal client with a one-time-pad layer. This repository is the iOS app.
It is a fork of [Signal-iOS](https://github.com/signalapp/Signal-iOS) (version 8.39.1.2043).

**Vernam is not affiliated with, endorsed by, or supported by Signal Messenger, LLC or the
Signal Technology Foundation.** "Signal" is their trademark. Do not send Vernam bugs to Signal.

## What it is

Vernam adds one thing to the Signal protocol. Two people who have met in person copy a
one-time pad from one phone to the other. Messages in that chat are encrypted with the pad and
then sent through Signal as usual. Signal's own encryption stays on, so a chat is never weaker
than Signal. The pad bits come from the phone's camera sensor noise. They are not from a
pseudo-random generator.

The Rust core (pad, entropy, transfer, FFI) is in the separate Vernam repository.
Its specification is `docs/SPEC-v0.md` there.

## Modified from Signal (AGPL-3.0, section 5a)

This program is a modified version of Signal-iOS, changed by the Vernam project.
Signal-iOS is copyright Signal Messenger, LLC and is licensed under the GNU AGPL-3.0 (`LICENSE`).

- Base: Signal-iOS 8.39.1.2043.
- First Vernam change: 2026-12-06. Later changes, with their dates, are in `git log` on the `vernam` branch.
- Vernam changes touch these places:
  - New code in `SignalServiceKit/Vernam/`, `Signal/Vernam/` and `VernamKit/`.
  - Hooks in upstream files, each marked `// VERNAM:`. Find them with `git grep -n "VERNAM:"`.
  - A new bundle prefix (`chat.vernam`; changed 2026-12-10: prefix im.vernam -> chat.vernam), name and icon, the `vernam://` URL scheme, and no Signal team ids.
  - Features that need Signal's own services are off: donations, the paid Signal Backups
    subscription and MobileCoin payments. One flag, `BuildFlags.signalOnlyFeatures`, controls them.
  - Remote backups to Signal's servers (the free tier and the paid tier) cannot be turned on.
    `BuildFlags.remoteBackupsAllowed` follows `signalOnlyFeatures`; `BackupPlanManager` and
    `BackupEnablingManager` refuse any plan but disabled. On-device backups and device transfer stay.
    A lost phone loses its history unless the user kept an on-device backup.
  - Debug logs are never uploaded to debuglogs.org. They export as a local zip file.
  - Support mail goes to a Vernam address, not to Signal.
  - Export compliance: `ITSAppUsesNonExemptEncryption` is `true` in `Signal/Signal-Info.plist` and
    `SignalShareExtension/Info.plist` (Signal ships `false`). In App Store Connect, answer that the
    app uses encryption, and that it uses standard algorithms not provided by the Apple OS.
    Leave France out of the App Store until an ANSSI declaration exists. Basis:
    `docs/research/16-launch-decisions-2026-12-09.md` section 2 in the Vernam repository.
- The corresponding source of every build is this repository at the tagged commit, plus the
  `vernam`, `vernam-otp` and `camera-entropy` commits it was built from (listed with each release).

## Status and claims

Vernam is early, unreleased software. Read this before you rely on it.

- **Claim.** A pad message is epsilon-secure under a physical model of the entropy source
  (the camera noise) and the pad hand-over. The model, the extractor and the bound are in the
  Vernam repository (`docs/SPEC-v0.md`).
- **Not claimed.** There is no claim against a compromised phone, a compromised camera or OS,
  or a person who can see the screen while you transfer the pad.
- **Not claimed.** Vernam does not claim "perfect secrecy" or "unbreakable" encryption.
- **No cryptographer has reviewed Vernam.** The design and the code are unaudited.
- Metadata is not hidden. Signal's servers still see who talks to whom, and when.
- Calls: PushKit is removed, so a call cannot ring the phone in the background.
  Open the app to take a call.
- Several Signal features are changed or off. See the list above.

The detailed status is in the Vernam repository, `docs/STATUS.md`. The iOS map is
`docs/integration/ios.md` there.

## Push

Vernam never gives Signal a push token. A MollySocket server stays logged in as a linked device
and wakes the phone through a push-gateway and APNs. The design is
`docs/research/15-push-architecture-2026-12-09.md` in the Vernam repository.

- **The logic is the shared Rust core** (`crates/vernam-push`, the `PushMachine` of `vernam-ffi`),
  the same code as the Android app. It builds and reads every request and decides every step.
- **Swift keeps the platform parts** (`SignalServiceKit/Vernam/Push/`): the URLSession transport
  (`VernamPushClients.swift`), the libsignal device link and unlink (`VernamMollySocketLinker.swift`),
  the APNs token (`SyncPushTokensJob`), the Keychain store, and the screens (`Signal/Vernam/`).
- **The state is in the Keychain only** (service `vernam.push`, account `core-state`). It holds the
  MollySocket device password. A pre-core item (account `state`) is converted once. No release
  carried that format.
- **No hosted MollySocket (Andrew, 2026-12-11).** Vernam does not run one: it would hold every
  user's Signal linked-device credentials, and Cloudflare, which ends TLS for Vernam's hosts, would
  see them too. The hosted choice, its consent screen (`VernamHostedConsentViewController`) and
  `enableHosted` were removed; `check-push-contract.sh` fails if they come back. The user's own
  MollySocket is the only server choice. APNs still goes through the push-gateway.
- **The push-gateway is not live yet** (`VernamPushConfig.gatewayLive`, was `hostedServersLive`).
  `https://push.vernam.chat` runs dry-run with no APNs key. Until it is live, a self-hosted
  MollySocket also needs a typed gateway URL.

Behaviour changes from the pre-core Swift code (core `crates/vernam-push/README.md`):

1. A failed first "Connect" keeps the chosen servers. The next token sync (at launch) retries it.
   Settings shows the mode and the error in "Last result".
2. A server URL with characters outside RFC 3986 (a space, a quote, non-ASCII) is refused.
3. A failed MollySocket `/discover` is now recorded in "Last result" and "Last check".
4. A typed self-hosted gateway is stored as typed. The "Vernam push gateway" default is resolved
   when you tap Connect.

## Pad transfer

A pad goes from one phone to the other, or from a phone to a linked computer, only over a local
link (Vernam `docs/SPEC-v0.md` 5.11 and 5.12, Andrew's decision of 2026-12-09). It never crosses
the internet. The only network path for pad-derived bytes is an ordinary pad message.

- **Ways.** The receiver shows a QR code or a 10-digit code. The sender scans it or types it. The
  link is the same Wi-Fi, a hotspot (this iPhone's Personal Hotspot, or an Android phone's hotspot
  named in its QR), or a cable. The QR prefix is `vernam-xfer:2:` (core wire version 2). A build
  on an older core cannot pair with this one.
- **No courier file.** The `.vpadx` courier, the share sheet, the Files exporter and the
  document picker are removed. A share sheet can send the file through iCloud, mail or a
  messenger. An older build's `Vernam/courier/` pairings are deleted when the pad screen opens.
- **Receiver hints** (`SignalServiceKit/Vernam/Setup/VernamLocalNetwork.swift`): Wi-Fi (`en0`), the
  hotspot (`bridge*`) and Ethernet `en*` links only, each checked with the core's
  `transferAddressAllowed`. Never cellular, a VPN (`utun`, `ipsec`), AWDL or loopback. Wired links
  come first, including a self-assigned `169.254` address. The listener binds `[::]:0` when the
  kernel's `net.inet6.ip6.v6only` is 0, else `0.0.0.0:0`. IPv6 hints are advertised only for the
  dual-stack socket: unique-local addresses, and link-local addresses of wired links. Global IPv6
  is not advertised.
- **Sender check.** Each IPv4 or unique-local hint is kept only if the kernel routes it out of a
  Wi-Fi, hotspot or Ethernet interface (a route lookup that sends no packet). A scanned QR is
  rewritten with the kept hints. With no local hint left, nothing is sent. An IPv6 link-local hint
  is tried only on the wired interfaces (`TransferOptions.linkLocalScopes`).
- **After the transfer.** The connection's local address (`PendingPad.route()`) must be on a
  local link, or the pad is shredded. A copy to a linked computer returns no route, so for a copy
  the hint check before the copy is the only app-side guard.
- **Cable.** Use a USB-C Ethernet adapter on each phone and a network cable between them. Turn on
  Airplane Mode and keep Wi-Fi off, so the pad can only use the cable. The screen shows no
  "Wired" label.
- **Screen capture** (research 17 B6). The QR code, the 10-digit code and the verify code sit in
  a secure text-field layer, which iOS leaves out of screenshots and recordings. That layer is
  not a public API. If iOS lays the field out differently, the app logs it and only the next two
  guards apply. The codes are hidden while the screen is recorded, mirrored or shared, and while
  the app is in the app switcher. A screenshot while a QR or code is still valid stops the
  transfer, so that code is never used.

Not tested on a device: no transfer has run on a real iPhone on this core. The cable path, the
`169.254` address on an iPhone with a USB-C Ethernet adapter, the dual-stack listener, the route
checks and the screen-capture guards are built for the simulator only. Whether
the secure layer still hides content on iOS 26 and 27 is not verified. A cable to an Android phone
(USB tethering or an adapter) is not tested either. See Vernam `docs/STATUS.md` items 11 and 15.

## Build

You need a Mac, Xcode 26.2 and a Rust toolchain.

1. Clone this repository, the Vernam core and the core's two library crates as sibling
   directories (the core builds the libraries by path):

   ```sh
   git clone -b vernam https://github.com/andrewschreiber/vernam-ios
   git clone https://github.com/andrewschreiber/vernam
   git clone https://github.com/andrewschreiber/vernam-otp
   git clone https://github.com/andrewschreiber/camera-entropy
   ```

   The core must be at the revision the FFI bindings were generated from. The Swift bindings
   in `VernamKit/Sources/VernamFfi/VernamFfi.swift` match core `ccfa4da` (the first public
   commit). Check out that commit (or a later one that your `sync-ffi.sh` run copies from).
   A different revision gives a binding checksum mismatch at run time.
   Set `VERNAM_DIR` if the core is not at `../vernam`. Core revisions named in this repository's
   history before 2026-12-17 refer to the core's history before publication, which is not public.

2. Build the Rust artifact and copy it in. This builds the `VernamFfi` xcframework
   (`crates/vernam-ffi`) and puts it in `VernamKit/`. The xcframework is not in git.
   Without it, Swift package resolution fails.

   ```sh
   cd vernam-ios
   Scripts/vernam/sync-ffi.sh --build
   ```

3. Build the app (simulator, unsigned):

   ```sh
   DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
   xcodebuild -workspace Signal.xcworkspace -scheme Signal -configuration Debug \
     -destination "generic/platform=iOS Simulator" CODE_SIGNING_ALLOWED=NO build
   ```

   For a device, create `Config/User.xcconfig` (gitignored) with your own
   `SIGNAL_BUNDLEID_PREFIX = <your prefix>` and `DEVELOPMENT_TEAM = <your team id>`. The Vernam
   prefix `chat.vernam` (in `Config/Project.xcconfig`) signs only under the Vernam team.
   [BUILDING.md](BUILDING.md) has the upstream steps.

## Checks

Run these after a change and after every upstream merge. They need no build.

```sh
Scripts/vernam/check-rebrand.sh
Scripts/vernam/test-carrier.sh
Scripts/vernam/check-push-contract.sh
Scripts/vernam/test-transfer.sh
```

## Security

Report a vulnerability in Vernam to security@vernam.chat. See [SECURITY.md](SECURITY.md).
A flaw in Signal itself goes to Signal.

## License

GNU AGPL-3.0-only. See [LICENSE](LICENSE). This includes the Vernam additions.

## Cryptography notice

This distribution includes cryptographic software. The country in which you currently reside may
have restrictions on the import, possession, use, and/or re-export to another country, of
encryption software. Before using any encryption software, check your country's laws,
regulations and policies concerning the import, possession, or use, and re-export of encryption
software, to see if this is permitted. See <http://www.wassenaar.org/> for more information.

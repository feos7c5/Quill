# Quill

Sign and install IPAs directly on the iPhone, with your own certificate or your Apple ID, no computer required. Requires **iOS 27**.

## Status

| Part | State |
| --- | --- |
| Rust core and app logic | unit tests run on every build |
| App and widget | build in CI with Xcode 27, no warnings in project code |
| On-device behaviour | in active testing |

## Download

Every push to `main` builds an unsigned IPA and publishes it as the `latest` release:
**Releases → Latest build → Quill.ipa**. Sign it with your own account before installing.

## Build locally

Requirements: macOS with Xcode 27, Homebrew, Rust (rustup).

```sh
brew install xcodegen
./setup.sh            # fetches Zsign, builds the Rust core, generates the project
open Quill.xcodeproj
```

After changing the Rust core run `REBUILD_CORE=1 ./setup.sh`. In Xcode, pick your team under *Signing & Capabilities* and adjust the bundle ID (`com.example.quill`) and app group.

## Setup on the iPhone

1. Turn on **Developer Mode** (Settings → Privacy & Security).
2. In Quill tap **Koppeln**, then pick Quill in Settings → Privacy & Security → Developer Mode and enter the code Quill shows.
3. Allow the VPN configuration. **Quill Tunnel** connects Quill to the device services at `10.7.0.1`.
4. Sign in with your Apple ID or an App Store Connect API key, or import a `.p12` with a matching profile.

The built-in tunnel needs a paid Apple developer account and has to survive re-signing. Otherwise use *Konto → Gerät → WireGuard* in Quill: the WireGuard app with the included `Quill-Loopback.conf` sends `10.7.0.1` to Quill, which returns the packets to the iPhone.

## Features

| Area | What it does |
| --- | --- |
| Sign & install | Pick an IPA or load one from a URL; signs and installs in one step with progress and log; a new IPA or changed details are offered for re-signing |
| Installed apps | Remaining days, refresh (keeps data), refresh all, remove, reminder one day before expiry; apps deleted from the iPhone disappear on the next start |
| Apple account | Sign-in with 2FA, team selection, device registration, app IDs, automatic certificate and profiles |
| Pairing | On-device pairing (iOS 27), import of a remote pairing file, `quill://pairing?data=…` |
| UDID | Read through pairing |
| Certificates | Import `.p12` / `.mobileprovision` / `.cer` / `.zip`, export `.p12` behind Face ID, CSR, revocation check |
| LiveContainer | Downloads the official release, signs it and hands over the certificate; each app can be installed on its own or in LiveContainer |
| Automation | App Intents for Shortcuts: refresh apps, status, days until expiry, start tunnel |
| Widget | Home Screen, Lock Screen and a Control Center button |
| Other | File browser, app library, AltStore-format sources, password-protected Wi-Fi transfer, installation via `itms-services` without pairing |

## Automatic refresh

Create a personal automation in Shortcuts (daily, run immediately) with the action *Apps erneuern*. Quill starts its tunnel itself.

The Apple ID password must be saved for refresh. If Apple asks for a verification code, the action stops with a message instead of hanging.

## Layout

```
QuillCore/        Rust core (static library), C header in include/
  src/pairing.rs  pairable host, pairing code, pairing file
  src/device.rs   remote pairing → TLS-PSK tunnel → RSD → lockdown, AFC, installation
  src/loopback.rs counterpart of the WireGuard app at 127.0.0.1:51820
  src/account.rs  Apple sign-in, 2FA, teams, app IDs, signing (isideload)
  src/crypto.rs   CSR and PKCS#12 helpers
Quill/            SwiftUI app (App, Services, Features, Intents, Shared)
  Logic/          platform-independent logic, tested with `swift test`
QuillWidget/      widget and Control Center extension
QuillTunnel/      packet tunnel to the device services
Tests/            unit tests for Quill/Logic
scripts/          build-core.sh
```

## Privacy

Keys, the pairing file and credentials stay on the device (file protection, device-only keychain). During Apple sign-in Quill talks to Apple and to an **anisette server** (default `ani.iloader.app`, configurable in settings) that provides device identifiers an app cannot generate itself. That server sees the IP address, not the password.

## Known limits

- iOS 27 only.
- Free Apple IDs cannot use the built-in tunnel and need the WireGuard app (Wi-Fi only, while Quill is running).
- Free Apple IDs: 7 days validity, three active apps, a small weekly app ID quota.
- Background refresh by iOS is best effort; the Shortcuts automation is the reliable path.
- While pairing, Quill plays silent audio to stay alive in the background.
- The widget needs an app group; without it the app works and the widget shows a hint.
- UI languages: German, English, French, Spanish, Italian, Turkish.

## Dependencies

- [idevice](https://github.com/jkcoxson/idevice) (MIT): pairing, tunnel, device services
- [isideload](https://github.com/nab138/isideload) (MIT): Apple account and developer services
- [boringtun](https://github.com/cloudflare/boringtun) (BSD-3-Clause): WireGuard protocol
- zsign (MIT) via `khcrysalis/Zsign-Package`, with OpenSSL (Apache 2.0)
- ZIPFoundation (MIT)
- Rust crates under MIT/Apache-2.0, see `QuillCore/Cargo.lock`

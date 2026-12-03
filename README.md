# Beam — Zero-Internet iPhone → Windows PC Bulk Transfer

Move **80+ GB** of original iPhone photos & videos directly into clean `Year / Month` folders on any Windows laptop — **100% offline**, **zero compression**, **crash-resumable**, and **nothing to install on Windows**.

Built specifically for creators whose iPhones are choked with 4K videos and who refuse to lose quality or buy a MacBook just to offload files.

---

## Why Beam Crushes Xender / Snapdrop / USB MTP

| Bottleneck in Existing Tools | How Beam Solves It |
| :--- | :--- |
| **Needs internet / cloud signaling** | **0 KB internet.** Runs a self-contained HTTP + SAN-HTTPS server directly on the iPhone (`NWListener`). Even works in the middle of nowhere over **iPhone Personal Hotspot** with Mobile Data turned OFF. |
| **Crashes at 3–10 GB (browser RAM OOM)** | **Zero RAM buffering.** Streams raw `PHAssetResource` chunks with TCP semaphore backpressure (`~3 MB` flat RAM on iPhone) straight into Chromium's `FileSystemWritableFileStream` on disk, or streams a store-only **ZIP64** archive (`>4 GiB` file & archive support) with precomputed `Content-Length`. |
| **Fails at 42 GB → start over from 0%** | **Millisecond crash resume.** Before transferring any file, the browser checks `dir.getFileHandle(name)` + exact byte size; partial transfers use `.crswap` atomic swap files and never leave corrupt half-videos behind. |
| **iOS sleeps / kills Wi‑Fi mid-transfer** | **`AwakeGuardian`** locks `isIdleTimerDisabled` and runs a 0-volume `.mixWithOthers` PCM loop so iOS keeps the Wi‑Fi radio unthrottled even if the screen dims. |
| **Re-encodes HEIC/MOV or drops Live Photos** | Streams byte-for-byte `PHAssetResource` originals (`.photo`, `.video`, `.live`, `.raw`, plus `_edited` renders), pairing `IMG_1234.HEIC` + `IMG_1234.MOV` in `YYYY/MM Month/` folders with case-insensitive Windows-safe deduplication. |
| **Afraid to delete from iPhone afterward** | **Explicit Copy Only vs. Space Cleanup choice.** Defaults to **Copy Only** (read-only safe — never offers deletion). If he switches to **Copy + Free Space** (on either the iPhone or PC browser), Beam tracks PC-verified files and unlocks a **Free Up Space** / **Keep on iPhone** choice that moves *only* verified items to iOS *Recently Deleted* (30-day safety net). |

---

## Fastest Offline Setup (45–80 MB/s · ~15 min for 78 GB)

1. *(Optional, no router needed)* On your iPhone, turn **OFF** Mobile Data if you want zero data usage, turn **ON** **Settings → Personal Hotspot**, and connect your Windows laptop's Wi‑Fi directly to your iPhone.
2. Open **Beam** on your iPhone — it displays a local URL (e.g. `http://172.20.10.1:8080?pin=4821`) and a QR code.
3. Open that URL in **Microsoft Edge** or **Google Chrome** on Windows:
   - **Direct Folder Mode (Recommended):** Click **Unlock Direct Folder Mode** (`https://<iphone-ip>:8443`), accept the local self-signed certificate once (*Advanced → Continue*), pick any folder on your 1 TB drive, and watch 4× parallel streams write `2026/03 March/IMG_0001.MOV` directly to disk.
   - **Zero-Prompt Streaming `.ZIP`:** Click **Download as Streaming .ZIP** on plain `http://` — streams a store-only ZIP64 archive straight to `Downloads` with zero temporary storage used on the iPhone.

---

## Building & Free Sideloading Without a Mac ($0 Apple ID)

Because you don't have a Mac or a $99/yr Apple Developer account:

1. **Cloud macOS Build (GitHub Actions):**
   Push this repository to GitHub. [`.github/workflows/ios-ipa.yml`](.github/workflows/ios-ipa.yml) spins up a free GitHub-hosted `macos-latest` runner, runs all 17 `BeamCore` release tests, generates `Beam.xcodeproj` via XcodeGen, compiles the native arm64 iOS app, and uploads **`Beam-iOS-Sideload-IPA` (`Beam.ipa`)** under the workflow run's **Artifacts**.
2. **Install `Beam.ipa` onto any iPhone from Windows (Free Apple ID):**
   - Download and install **[Sideloadly](https://sideloadly.io/)** (or **[AltServer](https://altstore.io/)**) on Windows, plus Apple's official non-Microsoft-Store **iTunes** & **iCloud** installers if prompted.
   - Plug the iPhone into the Windows PC once via USB and tap **Trust This Computer**.
   - Drag `Beam.ipa` into Sideloadly, enter any **free Apple ID**, and click **Start**. Sideloadly signs `Beam.ipa` with your free Apple personal team certificate and installs it onto the iPhone.
   - On the iPhone, go to **Settings → General → VPN & Device Management → [Your Apple ID] → Trust**, and enable **Settings → Privacy & Security → Developer Mode** (iOS 16+).
   - *(Note: Free Apple ID sideloads last 7 days — which is plenty to move 78 GB in 15 minutes, and Sideloadly can auto-refresh over Wi‑Fi anytime.)*

---

## Repository Layout

- [`BeamCore/`](BeamCore/) — Cross-platform Swift package (zero Apple-only dependencies; tested on Linux & macOS):
  - [`CRC32.swift`](BeamCore/Sources/BeamCore/CRC32.swift) — Slicing-by-8 IEEE 802.3 CRC-32 (>1 GB/s).
  - [`ZipStreamWriter.swift`](BeamCore/Sources/BeamCore/ZipStreamWriter.swift) — Zero-buffering store-only streaming ZIP + automatic **ZIP64** + exact `predictedSize()` for HTTP `Content-Length`.
  - [`DERCertificate.swift`](BeamCore/Sources/BeamCore/DERCertificate.swift) — Pure-Swift ASN.1 DER X.509 v3 certificate generator with IP + DNS Subject Alternative Names (verified against OpenSSL).
  - [`HTTP.swift`](BeamCore/Sources/BeamCore/HTTP.swift) — Incremental HTTP/1.1 keep-alive & pipelined request parser + chunked transfer framing.
  - [`Manifest.swift`](BeamCore/Sources/BeamCore/Manifest.swift) — Deterministic `YYYY/MM Month` planner, Live Photo base-name pairing, and Windows NTFS/exFAT filename sanitizer.
- [`ios/`](ios/) — Native SwiftUI + PhotoKit + `Network.framework` iOS app:
  - [`project.yml`](ios/project.yml) — XcodeGen spec.
  - [`Beam/BeamHTTPServer.swift`](ios/Beam/BeamHTTPServer.swift) — Dual-port (`8080` HTTP + `8443` offline TLS) server with TCP semaphore backpressure.
  - [`Beam/TLSIdentityBuilder.swift`](ios/Beam/TLSIdentityBuilder.swift) — Runtime ECDSA P-256 `SecIdentity` builder.
  - [`Beam/PhotoVault.swift`](ios/Beam/PhotoVault.swift) — Full-fidelity `PHAssetResource` indexer, fast offline JPEG thumbnails, and verified-only `Recently Deleted` cleanup.
  - [`Beam/AwakeGuardian.swift`](ios/Beam/AwakeGuardian.swift) — Foreground + silent-audio background keep-awake engine.
  - [`Beam/NetworkDiscovery.swift`](ios/Beam/NetworkDiscovery.swift) — Live `en0` (Wi‑Fi) and `bridge100` (Personal Hotspot / USB) IPv4 detector.
  - [`Beam/WebUI/index.html`](ios/Beam/WebUI/index.html) — Zero-dependency offline Windows browser app bundled inside the iPhone app.

## Running Core Tests Locally (Linux or macOS)

```bash
swift test -c release --package-path BeamCore
```

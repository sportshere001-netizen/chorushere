# ChorusHere — Local-Network Encrypted Multi-Device Sync Speaker

Synchronize audio playback and live intercom voice across nearby Android phones and Windows PCs over a private local Wi-Fi or Hotspot network — **built with X25519 + ChaCha20-Poly1305 encryption and zero external analytics or cloud servers.**

Created and open-sourced by **Netizen Here Lab** (`sportshere001-netizen`).

---

## Free Downloads (Latest Release)

* **Android (APK):** [Download Latest Android APK](https://github.com/sportshere001-netizen/chorushere/releases/latest)
* **Windows 10 / 11 (x64 ZIP):** [Download Latest Windows App](https://github.com/sportshere001-netizen/chorushere/releases/latest)
* **Verification Checksums (`SHA256SUMS.txt`):** Attached to every tagged GitHub Release.

### Quick Install
* **Android:** Download `ChorusHere-Android.apk`, tap to install (allow *Install unknown apps* if prompted).
* **Windows:** Download `ChorusHere-Windows-x64.zip`, extract all files, and launch `chorushere.exe` (allow Windows Firewall access on Private networks when prompted).

---

## Tested Platform Compatibility Matrix

We only list platforms as **Supported** once verified on real hardware:

| Platform | Status | Verified Capabilities | Known Limitations |
| :--- | :--- | :--- | :--- |
| **Android 10–16** | **Supported (Primary)** | Local playlist sync, encrypted QR/PIN join, OS media volume sync, live mic intercom, Bluetooth/wired output detection & saved calibration, Wi-Fi offline binding. | Some OEMs restrict in-app `LocalOnlyHotspot` (use built-in **Open Phone Hotspot Settings** button). Android `AudioPlaybackCapture` cannot capture DRM-restricted apps that opt out of playback capture. |
| **Windows 10 / 11 (x64)** | **Supported (Primary)** | Local playlist sync, encrypted join/host, WASAPI system audio loopback broadcast, Windows endpoint volume sync, live mic intercom, 1-tap Windows Mobile Hotspot Settings launcher. | Windows Firewall must allow local LAN traffic on TCP `8765` and UDP `8766–8767`. |
| **macOS / Linux / iOS** | **Experimental (Community CI Builds)** | Compiled via GitHub Actions for open-source contributors. | Not yet verified on physical Apple/Linux hardware; system-audio loopback is currently Windows/Android only. |
| **Wear OS** | **Not Supported** | — | No watch-specific UI or lifecycle support yet. |

---

## Core Architecture & Security (`v1.2.0`)

* **Zero-Secret LAN Discovery:** UDP discovery beacons (`8766`) broadcast only non-sensitive metadata (`roomId`, room name, IP, port, peer count). Room PINs, QR secrets, and hotspot passwords are never broadcast.
* **Strong Authentication & Brute-Force Protection:**
  * **QR Code Join:** 128-bit cryptographic secret verified via HMAC-SHA256 challenge-response.
  * **Manual PIN Join:** 6-digit CSPRNG PIN paired with **Host Tap-to-Admit** approval.
  * **Abuse Mitigation:** 5 failed auth attempts lock out the remote IP for 5 minutes; unauthenticated sockets close after 8 seconds; hard cap of 100 WebSocket peers; authenticated 192-bit tokens on all Host and Relay HTTP audio endpoints.
* **End-to-End Local Encryption:** Ephemeral **X25519 ECDH** key exchange wraps a 256-bit **ChaCha20-Poly1305 AEAD** session key used for all post-handshake control messages and live PCM audio frames.
* **Microphone Privacy Shield:** A Host can never silently open a guest's microphone. Every device enforces an independent local consent latch, displays a bright red **MICROPHONE IS LIVE** banner with a 1-tap **Stop Mic** button, and never auto-resumes mic streaming after a disconnect/reconnect.
* **Synchronized Volume Controls (Clear Scope):** Separates **Master Room Volume**, **Per-Device Playback Volume**, and optional **OS Media Volume Sync** (Android `STREAM_MUSIC` / Windows `IAudioEndpointVolume`). External Bluetooth speaker/soundbar hardware amplifiers remain controlled by their own physical buttons. The default 85% software cap reduces sudden gain spikes but is not a calibrated decibel/SPL hearing-safety guarantee.
* **Eco-Listener Mode (Measured Power Behavior):** When a device is unplugged below 25% battery, ChorusHere stops its local HTTP relay server and slows clock-sync pings from 6s to 15s to reduce radio and CPU wakeups.

---

## Synchronization, Benchmarks & Verification

* **Bluetooth & Home Theater Alignment:** Wireless codecs (SBC/AAC) and soundbar DSP add real delay (often 150–300 ms) that varies by brand. ChorusHere provides an initial OS/route estimate, an in-app **Test Sync Click** pulse, per-device **Sync Trim**, and **Save Sync Trim** so your measured offset is remembered automatically for each Bluetooth speaker.
* **Multi-Client Load Benchmark:** Run `dart run tool/load_benchmark.dart 100` to benchmark real X25519 handshakes, clock-sync RTT, and ChaCha20-Poly1305 audio frame decryption across up to 100 concurrent virtual clients. See **[TESTING_AND_AUDIT.md](TESTING_AND_AUDIT.md)** for full offline network verification, security tests, and real-hardware results.

---

## Reproducible Build From Source

~~~bash
flutter pub get
flutter analyze
flutter test
flutter build apk --release
flutter build windows --release
~~~

---

## Legal, Privacy & Security Compliance

* **License:** [Apache License 2.0](LICENSE)
* **Security Policy:** [SECURITY.md](SECURITY.md)
* **Testing & Audit Evidence:** [TESTING_AND_AUDIT.md](TESTING_AND_AUDIT.md)
* **Privacy Policy:** [PRIVACY_POLICY.md](PRIVACY_POLICY.md)
* **Terms of Use:** [TERMS_OF_USE.md](TERMS_OF_USE.md)
* **Third-Party Notices:** [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)
* **Contact:** `sportshere001@gmail.com` or [GitHub Issues](https://github.com/sportshere001-netizen/chorushere/issues)

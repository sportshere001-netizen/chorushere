# ChorusHere v1.4.0 — Independent Verification & Audit Report

**Audit Date:** 2026-12-28
**Build Verified:** `v1.4.0+5` (`flutter analyze`: 0 issues; `flutter test`: 5/5 passing; Android APK `74.1 MB` & Windows x64 `.exe` built cleanly)

This document tracks reproducible engineering evidence across five release acceptance areas: **Security**, **Offline Operation**, **Audio Synchronization**, **Stress Scaling**, and **Failure Recovery**.

---

## 1. Security Verification

### Automated Cryptographic & Defense Test Suite
~~~bash
flutter analyze
flutter test
~~~
Verified passing (`+5: All tests passed!`) in `test/widget_test.dart`:
- [x] QR v2 deep-link enforces >= 128-bit secret and rejects short/weak tokens.
- [x] HMAC-SHA256 challenge-response validates 6-digit CSPRNG PINs without sending plaintext credentials.
- [x] X25519 ECDH key wrapping + ChaCha20-Poly1305 AEAD encrypts control & audio frames, rejects 1-bit ciphertext tampering, and blocks exact packet replay (`NonceReplayGuard`).
- [x] Per-IP `SecurityRateLimiter` enforces a 5-failure / 5-minute lockout and a 3-socket per-IP unauthenticated Slowloris cap.
- [x] Backend SSRF relay validator (`validatePrivateRelayUrl`) and client download guard (`isSafeLocalDownloadUrl` + `followRedirects = false`) reject public IPs, wrong peer IPs, octal IP tricks, and privileged ports.
- [x] Client enforces independent `_userRequestedMic` latch so Host cannot activate a remote mic without explicit local user action.

### Live Local HTTP Hardening Verification (`curl.exe` on `v1.4.0` Windows Host)
- [x] Unauthorized `GET /audio?token=wrong-token` returns `HTTP/1.1 403 Forbidden` with `x-content-type-options: nosniff`, `x-frame-options: DENY`, `cache-control: no-store`, and `referrer-policy: no-referrer`.
- [x] `POST /audio` returns `HTTP/1.1 405 Method Not Allowed`.
- [x] Malformed `Range: bytes=0-abc` and inverted `Range: bytes=999999999-1` headers are rejected cleanly without crashing the server.
- [x] UDP discovery beacon (`HostEngine._sendDiscoveryBeacon`) transmits zero secrets (no PIN, no QR secret, no Wi-Fi password).

---

## 2. Offline & Zero-Tracking Verification
**Why Android `INTERNET` permission exists:** Android requires `android.permission.INTERNET` to open local Wi-Fi sockets (`192.168.x.x` / `172.16-31.x.x` / `10.x.x.x`). On Windows MSIX, `pubspec.yaml` declares **`privateNetworkClientServer` only** (excluding `internetClient` and `internetClientServer`), restricting sockets at the OS sandbox level to private LAN subnets.

**Reproducible Offline Audit Procedure:**
1. Disconnect router WAN / enable Airplane Mode + Wi-Fi or local Hotspot (zero internet).
2. On Windows, open **Resource Monitor -> Network -> TCP Connections** and filter by `chorushere.exe`.
3. Host a room, pair Android + Windows via QR/PIN, stream playlist audio and live mic intercom.
4. Confirm zero outbound DNS queries or public IP connections occur.

- Status: `[ ] Pending logged capture on offline router + Windows Resource Monitor`

---

## 3. Real-World Audio Synchronization Measurement
**How to measure real acoustic alignment:**
1. Place two devices side-by-side in a quiet room.
2. On the Host, tap **Test Sync Click** under Connected Devices.
3. Record both speakers on a third phone (or Audacity) and measure millisecond gap between peaks.
4. For Bluetooth soundbars/Home Theaters, adjust **Sync Trim** once and tap **Save Sync Trim** so the measured offset persists across reconnects.

| Tested Device Pair | Connection / Output | Measured Offset Before Trim | Measured Offset After Saved Trim |
| :--- | :--- | :--- | :--- |
| Windows Laptop + Android Phone | Local Wi-Fi (Built-in Speakers) | `[Pending measurement]` | `[Pending measurement]` |
| Android Phone + BT Soundbar/Theater | Local Wi-Fi + Bluetooth A2DP | `[Pending measurement]` | `[Pending measurement]` |

---

## 4. Multi-Client Encrypted Stress Benchmarks (Measured on 2026-12-28)
Reproduce on your own hardware:

~~~bash
dart run tool/load_benchmark.dart 10
dart run tool/load_benchmark.dart 50
dart run tool/load_benchmark.dart 100
~~~

*(Scope note: Measures real concurrent X25519 handshakes, encrypted clock-sync RTT, and ChaCha20-Poly1305 audio frame decryption over localhost loopback on Windows x64. Real-world Wi-Fi airtime and multi-speaker acoustic sync capacity depend on router hardware and wireless interference.)*

| Encrypted Clients | Handshake Total (ms) | Clock-Sync RTT Avg / Max | Frames Delivered | Failed AEAD | Process RSS RAM (Baseline -> Peak) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **10 Clients** | `189 ms` | `20.1 ms / 24 ms` | `400 / 400` | `0` | `255.5 MB -> 262.9 MB` |
| **50 Clients** | `372 ms` | `59.2 ms / 82 ms` | `2000 / 2000` | `0` | `251.3 MB -> 295.9 MB` |
| **100 Clients** | `588 ms` | `105.2 ms / 199 ms` | `4000 / 4000` | `0` | `250.3 MB -> 304.8 MB` |

---

## 5. Failure Recovery & Hardware Stability Checklist
- [ ] **Wi-Fi Drop Recovery:** Toggle Wi-Fi OFF for 5 seconds on a guest phone and back ON -> client auto-reconnects via encrypted `reconnectToken` without hanging or restarting the app.
- [ ] **Clean Host Shutdown:** Tap **Leave** on Host -> guests receive `HOST_SHUTTING_DOWN` and exit cleanly without reconnect loops.
- [ ] **Mic Privacy & Cast Priority:** Tap **Host Mic** or **Ask Host Permission to Speak** -> red **MICROPHONE IS LIVE** banner appears, voice plays clearly over ducked music/cast, and stops immediately on disconnect/Stop Mic.
- [ ] **Android Multi-Song Import:** Add 5+ songs at once on Android -> zero OOM crash.

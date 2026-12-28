# Third-Party Open-Source Notices & Global Compliance

ChorusHere is licensed under the **Apache License 2.0** by **Netizen Here Lab (`sportshere001-netizen`)** and incorporates the following open-source libraries. Full license texts are also viewable inside the app under **Settings -> Open-Source Licenses & Legal Notice**.

| Component | Purpose | License |
| :--- | :--- | :--- |
| **Flutter SDK & Dart** (Google) | Cross-platform UI and runtime framework | BSD 3-Clause |
| **cryptography** (`package:cryptography`) | Pure-Dart X25519 ECDH, ChaCha20-Poly1305 AEAD, HMAC-SHA256 & SHA-256 | Apache 2.0 |
| **media_kit & media_kit_libs_audio** | Cross-platform audio playback and EQ/DSP filters | MIT |
| **libmpv & FFmpeg** (bundled via `media_kit_libs_audio`) | Audio decoding and native `lavfi` equalizer/compressor filters | LGPL v2.1+ |
| **ZXing Android Embedded** (`com.journeyapps:zxing-android-embedded`) | Offline QR code scanning on Android | Apache 2.0 |
| **shelf, shelf_web_socket & web_socket_channel** | Embedded local HTTP and WebSocket sync server/client | BSD 3-Clause |
| **record & record_windows / record_android** | Low-latency microphone PCM capture | BSD 3-Clause / Apache 2.0 |
| **mp_audio_stream** | Real-time cross-platform PCM audio output | MIT |
| **qr_flutter** | Local QR room code generation | BSD 3-Clause |
| **network_info_plus, battery_plus** | Local LAN IP and battery health monitoring | BSD 3-Clause |
| **file_selector, path_provider, shared_preferences** | Local file selection, temp cache, and local settings | BSD 3-Clause |
| **permission_handler** | Runtime OS permission requests | MIT |
| **wakelock_plus** | Prevents sleep during active synchronized playback | BSD 3-Clause |
| **uuid, image & msix** | Random session IDs, build-time icon generation, Windows packaging | MIT / Apache 2.0 |

### LGPL Dynamic Linking Notice
Dynamic native libraries for `libmpv` and `FFmpeg` are packaged unmodified from upstream `media_kit_libs_*` releases in accordance with LGPL v2.1 redistribution terms.

### Encryption & Export Transparency Notice
ChorusHere uses standard, publicly available cryptographic algorithms (**X25519**, **ChaCha20-Poly1305**, **HMAC-SHA256**, **SHA-256**) solely for local-network session authentication and transport confidentiality. Source code is publicly published at `https://github.com/sportshere001-netizen/chorushere` under the Apache License 2.0.

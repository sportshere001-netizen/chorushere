# Security Policy — ChorusHere

## Security Architecture (v1.1.0+)
* **Zero-Secret Discovery:** Local UDP discovery beacons broadcast only non-sensitive room metadata (room name, local IP, port, and room ID). Room PINs, QR secrets, and hotspot credentials are never transmitted over discovery beacons.
* **Mutual Challenge-Response & Forward Secrecy:** Clients authenticate using HMAC-SHA256 challenge-response proofs and negotiate a fresh ephemeral **X25519 ECDH** shared secret to unwrap the room's 256-bit **ChaCha20-Poly1305 AEAD** session key.
* **Authenticated Encryption & Replay/Tamper Protection:** All post-handshake control messages and live audio packets carry Poly1305 authentication tags. Unauthenticated or tampered frames are dropped immediately.
* **Abuse & Brute-Force Mitigation:** Remote IPs are rate-limited (5 failed attempts trigger a 5-minute lockout), unauthenticated sockets time out after 8 seconds, and rooms enforce a 100-device connection cap plus Host Tap-to-Admit approval for PIN joins.

## Reporting a Vulnerability
If you discover a security issue in ChorusHere, please report it privately before public disclosure:
* **Email:** `sportshere001@gmail.com`
* **Private GitHub Advisory:** Open a private security advisory at `https://github.com/sportshere001-netizen/chorushere/security/advisories`

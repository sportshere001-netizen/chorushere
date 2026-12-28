import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

typedef JsonMap = Map<String, dynamic>;

class WrappedKeyBundle {
  final String hostPublicKeyB64;
  final String encryptedPayloadB64;

  WrappedKeyBundle({
    required this.hostPublicKeyB64,
    required this.encryptedPayloadB64,
  });
}

/// Bounded sliding-window nonce cache that rejects replayed ChaCha20-Poly1305 packets
/// without allowing forged unauthenticated packets to poison the cache.
class NonceReplayGuard {
  final int maxEntries;
  final Queue<String> _order = Queue<String>();
  final Set<String> _seen = <String>{};

  NonceReplayGuard({this.maxEntries = 1024});

  bool hasSeen(List<int> nonce) => _seen.contains(base64Encode(nonce));

  void remember(List<int> nonce) {
    final key = base64Encode(nonce);
    if (_seen.add(key)) {
      _order.addLast(key);
      while (_order.length > maxEntries) {
        _seen.remove(_order.removeFirst());
      }
    }
  }

  void clear() {
    _order.clear();
    _seen.clear();
  }
}

class SecurityRateLimiter {
  static const int maxFailedAttempts = 5;
  static const int maxUnauthedPerIp = 3;
  static const Duration failureWindow = Duration(seconds: 60);
  static const Duration lockoutDuration = Duration(minutes: 5);

  final Map<String, List<DateTime>> _failures = {};
  final Map<String, DateTime> _lockedUntil = {};
  final Map<String, int> _unauthedPerIp = {};
  int totalBlockedCount = 0;

  bool isExempt(String ip) => ip == '127.0.0.1' || ip == '::1';

  bool isLockedOut(String ip) {
    if (isExempt(ip)) return false;
    final until = _lockedUntil[ip];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _lockedUntil.remove(ip);
      _failures.remove(ip);
      return false;
    }
    totalBlockedCount++;
    return true;
  }

  /// Blocks per-IP Slowloris / handshake-slot exhaustion attacks.
  bool tryAcquireUnauthedSlot(String ip) {
    if (isExempt(ip)) return true;
    if (isLockedOut(ip)) return false;
    final cur = _unauthedPerIp[ip] ?? 0;
    if (cur >= maxUnauthedPerIp) {
      totalBlockedCount++;
      return false;
    }
    _unauthedPerIp[ip] = cur + 1;
    return true;
  }

  void releaseUnauthedSlot(String ip) {
    if (isExempt(ip)) return;
    final cur = _unauthedPerIp[ip] ?? 0;
    if (cur <= 1) {
      _unauthedPerIp.remove(ip);
    } else {
      _unauthedPerIp[ip] = cur - 1;
    }
  }

  void recordFailure(String ip) {
    if (isExempt(ip)) return;
    final now = DateTime.now();
    final list = _failures.putIfAbsent(ip, () => <DateTime>[]);
    list.removeWhere((t) => now.difference(t) > failureWindow);
    list.add(now);
    if (list.length >= maxFailedAttempts) {
      _lockedUntil[ip] = now.add(lockoutDuration);
      totalBlockedCount++;
    }
  }

  void recordSuccess(String ip) {
    _failures.remove(ip);
    _lockedUntil.remove(ip);
  }

  void reset() {
    _failures.clear();
    _lockedUntil.clear();
    _unauthedPerIp.clear();
    totalBlockedCount = 0;
  }
}

class ChorusSecurity {
  static final Chacha20 _aead = Chacha20.poly1305Aead();
  static final X25519 _x25519 = X25519();
  static final Hmac _hmac = Hmac.sha256();
  static final Sha256 _sha256 = Sha256();
  static final Random _rng = Random.secure();

  static const int nonceLength = 12;
  static const int macLength = 16;
  static const int routingTagBytes = 4;

  static Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (int i = 0; i < length; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  static String generateQrSecret() => base64UrlEncode(randomBytes(16));
  static String generateHighEntropyToken() => base64UrlEncode(randomBytes(24));

  static String generateSixDigitPin() {
    return _rng.nextInt(1000000).toString().padLeft(6, '0');
  }

  static String generateRoomId() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    return List.generate(8, (_) => chars[_rng.nextInt(chars.length)]).join();
  }

  static Future<Uint8List> deriveRoomRoutingTag(String roomId) async {
    final digest = await _sha256.hash(utf8.encode('chorushere-tag:$roomId'));
    return Uint8List.fromList(digest.bytes.sublist(0, routingTagBytes));
  }

  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    int diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Strict RFC-1918 private IPv4 validator (blocks octal tricks, hostnames, and public IPs).
  static bool isValidPrivateLanIp(String? ip) {
    if (ip == null || ip.isEmpty) return false;
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final p in parts) {
      if (p.isEmpty || p.length > 3) return false;
      if (p.length > 1 && p.startsWith('0')) return false;
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return false;
      octets.add(v);
    }
    final a = octets[0];
    final b = octets[1];
    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    return false;
  }

  /// Blocks SSRF: ensures a guest can only register a relay on its own verified LAN IP & port >= 1024.
  static String? validatePrivateRelayUrl({
    required String? rawUrl,
    required String expectedPeerIp,
    required String expectedToken,
  }) {
    if (rawUrl == null || rawUrl.isEmpty || expectedToken.isEmpty) return null;
    if (!isValidPrivateLanIp(expectedPeerIp)) return null;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme != 'http' || uri.userInfo.isNotEmpty) return null;
    if (uri.host != expectedPeerIp) return null;
    if (!uri.hasPort || uri.port < 1024 || uri.port > 65535) return null;
    if (uri.path != '/relay') return null;
    final providedToken = uri.queryParameters['token'] ?? '';
    if (!constantTimeEquals(utf8.encode(providedToken), utf8.encode(expectedToken))) {
      return null;
    }
    return 'http://${uri.host}:${uri.port}/relay?token=$expectedToken';
  }

  /// Client-side guard: refuses to fetch audio from public internet or privileged ports.
  static bool isSafeLocalDownloadUrl(String? rawUrl, {bool allowLoopback = false}) {
    if (rawUrl == null || rawUrl.isEmpty) return false;
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme != 'http' || uri.userInfo.isNotEmpty) return false;
    if (!uri.hasPort || uri.port < 1024 || uri.port > 65535) return false;
    if (uri.path != '/audio' && uri.path != '/relay') return false;
    if (allowLoopback && uri.host == '127.0.0.1') return true;
    return isValidPrivateLanIp(uri.host);
  }

  static String sanitizeLabel(
    String? raw, {
    String fallback = 'Speaker',
    int maxLen = 32,
  }) {
    if (raw == null) return fallback;
    final cleaned = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > maxLen ? cleaned.substring(0, maxLen) : cleaned;
  }

  static Future<String> computeAuthProof({
    required String credential,
    required String challengeNonce,
    required String roomId,
    required String deviceId,
  }) async {
    final mac = await _hmac.calculateMac(
      utf8.encode('$challengeNonce:$roomId:$deviceId'),
      secretKey: SecretKey(utf8.encode(credential)),
    );
    return base64UrlEncode(mac.bytes);
  }

  static Future<bool> verifyAuthProof({
    required String providedProofB64,
    required String expectedCredential,
    required String challengeNonce,
    required String roomId,
    required String deviceId,
  }) async {
    try {
      final providedBytes = base64Url.decode(providedProofB64);
      final expectedB64 = await computeAuthProof(
        credential: expectedCredential,
        challengeNonce: challengeNonce,
        roomId: roomId,
        deviceId: deviceId,
      );
      return constantTimeEquals(providedBytes, base64Url.decode(expectedB64));
    } catch (_) {
      return false;
    }
  }

  static Future<SimpleKeyPair> generateEcdhKeyPair() => _x25519.newKeyPair();

  static Future<WrappedKeyBundle> wrapSessionSecrets({
    required String clientPublicKeyB64,
    required JsonMap secretsJson,
    required String roomId,
  }) async {
    final hostKeyPair = await _x25519.newKeyPair();
    final hostPub = await hostKeyPair.extractPublicKey();
    final clientPub = SimplePublicKey(
      base64Url.decode(clientPublicKeyB64),
      type: KeyPairType.x25519,
    );

    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: hostKeyPair,
      remotePublicKey: clientPub,
    );
    final sharedBytes = await sharedSecret.extractBytes();
    final wrapKeyHash = await _sha256.hash([...sharedBytes, ...utf8.encode('wrap:$roomId')]);

    final box = await _aead.encrypt(
      utf8.encode(jsonEncode(secretsJson)),
      secretKey: SecretKey(wrapKeyHash.bytes),
      nonce: randomBytes(nonceLength),
      aad: utf8.encode(roomId),
    );

    return WrappedKeyBundle(
      hostPublicKeyB64: base64UrlEncode(hostPub.bytes),
      encryptedPayloadB64: base64UrlEncode(box.concatenation()),
    );
  }

  static Future<JsonMap?> unwrapSessionSecrets({
    required SimpleKeyPair clientKeyPair,
    required String hostPublicKeyB64,
    required String encryptedPayloadB64,
    required String roomId,
  }) async {
    try {
      final hostPub = SimplePublicKey(
        base64Url.decode(hostPublicKeyB64),
        type: KeyPairType.x25519,
      );
      final sharedSecret = await _x25519.sharedSecretKey(
        keyPair: clientKeyPair,
        remotePublicKey: hostPub,
      );
      final sharedBytes = await sharedSecret.extractBytes();
      final wrapKeyHash = await _sha256.hash([...sharedBytes, ...utf8.encode('wrap:$roomId')]);

      final box = SecretBox.fromConcatenation(
        base64Url.decode(encryptedPayloadB64),
        nonceLength: nonceLength,
        macLength: macLength,
      );
      final clearBytes = await _aead.decrypt(
        box,
        secretKey: SecretKey(wrapKeyHash.bytes),
        aad: utf8.encode(roomId),
      );
      return jsonDecode(utf8.decode(clearBytes)) as JsonMap;
    } catch (_) {
      return null;
    }
  }

  static Future<String> encryptControlMessage(
    JsonMap payload,
    SecretKey sessionKey,
    String roomId,
  ) async {
    final box = await _aead.encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: sessionKey,
      nonce: randomBytes(nonceLength),
      aad: utf8.encode('ctrl:$roomId'),
    );
    return jsonEncode({'enc': base64Encode(box.concatenation())});
  }

  static Future<JsonMap?> decryptControlMessage(
    String rawText,
    SecretKey sessionKey,
    String roomId, {
    NonceReplayGuard? replayGuard,
  }) async {
    try {
      final outer = jsonDecode(rawText) as JsonMap;
      final encB64 = outer['enc'] as String?;
      if (encB64 == null) return null;
      final box = SecretBox.fromConcatenation(
        base64Decode(encB64),
        nonceLength: nonceLength,
        macLength: macLength,
      );
      if (replayGuard != null && replayGuard.hasSeen(box.nonce)) {
        return null;
      }
      final clear = await _aead.decrypt(
        box,
        secretKey: sessionKey,
        aad: utf8.encode('ctrl:$roomId'),
      );
      replayGuard?.remember(box.nonce);
      return jsonDecode(utf8.decode(clear)) as JsonMap;
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List> encryptAudioPacket({
    required Uint8List plainFrame,
    required SecretKey sessionKey,
    required Uint8List roomRoutingTag,
  }) async {
    final box = await _aead.encrypt(
      plainFrame,
      secretKey: sessionKey,
      nonce: randomBytes(nonceLength),
      aad: roomRoutingTag,
    );
    final sealed = box.concatenation();
    final packet = Uint8List(routingTagBytes + sealed.length);
    packet.setRange(0, routingTagBytes, roomRoutingTag);
    packet.setRange(routingTagBytes, packet.length, sealed);
    return packet;
  }

  static Future<Uint8List?> decryptAudioPacket({
    required Uint8List packet,
    required SecretKey sessionKey,
    required Uint8List expectedRoutingTag,
    NonceReplayGuard? replayGuard,
  }) async {
    if (packet.length <= routingTagBytes + nonceLength + macLength) return null;
    for (int i = 0; i < routingTagBytes; i++) {
      if (packet[i] != expectedRoutingTag[i]) return null;
    }
    try {
      final box = SecretBox.fromConcatenation(
        Uint8List.sublistView(packet, routingTagBytes),
        nonceLength: nonceLength,
        macLength: macLength,
      );
      if (replayGuard != null && replayGuard.hasSeen(box.nonce)) {
        return null;
      }
      final clear = await _aead.decrypt(
        box,
        secretKey: sessionKey,
        aad: expectedRoutingTag,
      );
      replayGuard?.remember(box.nonce);
      return Uint8List.fromList(clear);
    } catch (_) {
      return null;
    }
  }
}

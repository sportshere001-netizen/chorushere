import 'dart:convert';
import 'dart:typed_data';
import 'package:chorushere/models/chorus_models.dart';
import 'package:chorushere/services/security_service.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChorusHere v1.4 Security & Defense Tests', () {
    test('QR v2 Deep-Link encodes 128-bit secret and rejects weak tokens', () {
      final secret = ChorusSecurity.generateQrSecret();
      final original = QrRoomPayload(
        roomId: 'RM8821AB',
        hostName: 'Family Hall',
        ip: '192.168.43.1',
        port: 8765,
        secret: secret,
        wifiSsid: 'ChorusOffline_01',
        wifiPass: 'pass1234',
      );
      final encoded = original.encode();
      expect(encoded, startsWith('chorushere://join?'));

      final decoded = QrRoomPayload.decode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.secret, secret);

      expect(
        QrRoomPayload.decode('chorushere://join?ip=192.168.1.2&port=8765&sec=1234'),
        isNull,
      );
    });

    test('HMAC-SHA256 challenge-response accepts valid PIN and rejects wrong PIN', () async {
      final pin = ChorusSecurity.generateSixDigitPin();
      expect(pin.length, 6);
      const nonce = 'random-nonce-123';
      const roomId = 'ROOM1234';
      const deviceId = 'dev-abc';

      final validProof = await ChorusSecurity.computeAuthProof(
        credential: pin,
        challengeNonce: nonce,
        roomId: roomId,
        deviceId: deviceId,
      );

      expect(
        await ChorusSecurity.verifyAuthProof(
          providedProofB64: validProof,
          expectedCredential: pin,
          challengeNonce: nonce,
          roomId: roomId,
          deviceId: deviceId,
        ),
        isTrue,
      );
      expect(
        await ChorusSecurity.verifyAuthProof(
          providedProofB64: validProof,
          expectedCredential: '000000',
          challengeNonce: nonce,
          roomId: roomId,
          deviceId: deviceId,
        ),
        isFalse,
      );
    });

    test('X25519 + ChaCha20-Poly1305 rejects bit-flip tampering AND packet replay', () async {
      const roomId = 'ROOM9999';
      final clientKp = await ChorusSecurity.generateEcdhKeyPair();
      final clientPub = await clientKp.extractPublicKey();
      final rawKey = ChorusSecurity.randomBytes(32);

      final wrapped = await ChorusSecurity.wrapSessionSecrets(
        clientPublicKeyB64: base64UrlEncode(clientPub.bytes),
        roomId: roomId,
        secretsJson: {'audioKey': base64UrlEncode(rawKey)},
      );

      final unwrapped = await ChorusSecurity.unwrapSessionSecrets(
        clientKeyPair: clientKp,
        hostPublicKeyB64: wrapped.hostPublicKeyB64,
        encryptedPayloadB64: wrapped.encryptedPayloadB64,
        roomId: roomId,
      );
      expect(unwrapped, isNotNull);

      final sessionKey = SecretKey(base64Url.decode(unwrapped!['audioKey'] as String));
      final tag = await ChorusSecurity.deriveRoomRoutingTag(roomId);
      final replayGuard = NonceReplayGuard();

      // First control decrypt succeeds; exact replay MUST fail
      final cipherJson = await ChorusSecurity.encryptControlMessage(
        {'type': 'STOP_ALL'},
        sessionKey,
        roomId,
      );
      final firstCtrl = await ChorusSecurity.decryptControlMessage(
        cipherJson,
        sessionKey,
        roomId,
        replayGuard: replayGuard,
      );
      expect(firstCtrl?['type'], 'STOP_ALL');

      final replayedCtrl = await ChorusSecurity.decryptControlMessage(
        cipherJson,
        sessionKey,
        roomId,
        replayGuard: replayGuard,
      );
      expect(replayedCtrl, isNull);

      // Audio packet AEAD + tamper + replay check
      final audioPlain = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
      final sealedAudio = await ChorusSecurity.encryptAudioPacket(
        plainFrame: audioPlain,
        sessionKey: sessionKey,
        roomRoutingTag: tag,
      );
      final audioGuard = NonceReplayGuard();
      expect(
        await ChorusSecurity.decryptAudioPacket(
          packet: sealedAudio,
          sessionKey: sessionKey,
          expectedRoutingTag: tag,
          replayGuard: audioGuard,
        ),
        equals(audioPlain),
      );
      expect(
        await ChorusSecurity.decryptAudioPacket(
          packet: sealedAudio,
          sessionKey: sessionKey,
          expectedRoutingTag: tag,
          replayGuard: audioGuard,
        ),
        isNull,
      );

      final sealedAudio2 = await ChorusSecurity.encryptAudioPacket(
        plainFrame: audioPlain,
        sessionKey: sessionKey,
        roomRoutingTag: tag,
      );
      sealedAudio2[sealedAudio2.length - 1] ^= 0xFF;
      expect(
        await ChorusSecurity.decryptAudioPacket(
          packet: sealedAudio2,
          sessionKey: sessionKey,
          expectedRoutingTag: tag,
          replayGuard: audioGuard,
        ),
        isNull,
      );
    });

    test('Rate limiter enforces 5-failure lockout AND 3-socket per-IP Slowloris cap', () {
      final limiter = SecurityRateLimiter();
      const attackerIp = '192.168.1.99';

      expect(limiter.tryAcquireUnauthedSlot(attackerIp), isTrue);
      expect(limiter.tryAcquireUnauthedSlot(attackerIp), isTrue);
      expect(limiter.tryAcquireUnauthedSlot(attackerIp), isTrue);
      expect(limiter.tryAcquireUnauthedSlot(attackerIp), isFalse);
      limiter.releaseUnauthedSlot(attackerIp);
      expect(limiter.tryAcquireUnauthedSlot(attackerIp), isTrue);

      for (int i = 0; i < 4; i++) {
        limiter.recordFailure(attackerIp);
        expect(limiter.isLockedOut(attackerIp), isFalse);
      }
      limiter.recordFailure(attackerIp);
      expect(limiter.isLockedOut(attackerIp), isTrue);
    });

    test('SSRF guards reject external domains, wrong peer IPs, octal IPs & privileged ports', () {
      const token = 'secret-room-token-123456';
      const peerIp = '192.168.1.42';

      // Valid relay from actual peer IP on unprivileged port
      expect(
        ChorusSecurity.validatePrivateRelayUrl(
          rawUrl: 'http://192.168.1.42:49152/relay?token=$token',
          expectedPeerIp: peerIp,
          expectedToken: token,
        ),
        equals('http://192.168.1.42:49152/relay?token=$token'),
      );

      // SSRF attempts MUST return null
      expect(
        ChorusSecurity.validatePrivateRelayUrl(
          rawUrl: 'http://evil.example.com:8080/relay?token=$token',
          expectedPeerIp: peerIp,
          expectedToken: token,
        ),
        isNull,
      );
      expect(
        ChorusSecurity.validatePrivateRelayUrl(
          rawUrl: 'http://192.168.1.1:80/relay?token=$token',
          expectedPeerIp: peerIp,
          expectedToken: token,
        ),
        isNull,
      );
      expect(
        ChorusSecurity.validatePrivateRelayUrl(
          rawUrl: 'http://user@192.168.1.42:49152/relay?token=$token',
          expectedPeerIp: peerIp,
          expectedToken: token,
        ),
        isNull,
      );

      // Client download URL guard
      expect(ChorusSecurity.isSafeLocalDownloadUrl('http://192.168.1.10:8765/audio?token=abc'), isTrue);
      expect(ChorusSecurity.isSafeLocalDownloadUrl('http://8.8.8.8:8765/audio?token=abc'), isFalse);
      expect(ChorusSecurity.isSafeLocalDownloadUrl('http://010.0.0.1:8765/audio?token=abc'), isFalse);
      expect(ChorusSecurity.isSafeLocalDownloadUrl('http://192.168.1.10:80/audio?token=abc'), isFalse);
    });
  });
}

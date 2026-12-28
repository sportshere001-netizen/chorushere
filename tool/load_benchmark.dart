import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:chorushere/services/security_service.dart';
import 'package:cryptography/cryptography.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

Future<void> main(List<String> args) async {
  final targetClients = args.isNotEmpty ? (int.tryParse(args.first) ?? 50) : 50;
  stdout.writeln('=== ChorusHere Encrypted Multi-Device Load Benchmark ($targetClients clients) ===');

  final baselineRssMb = ProcessInfo.currentRss / (1024 * 1024);
  final roomId = ChorusSecurity.generateRoomId();
  final qrSecret = ChorusSecurity.generateQrSecret();
  final rawAudioKey = ChorusSecurity.randomBytes(32);
  final sessionKey = SecretKey(rawAudioKey);
  final routingTag = await ChorusSecurity.deriveRoomRoutingTag(roomId);

  final activeSockets = <WebSocketChannel>[];
  int serverEncryptedSent = 0;

  final wsHandler = webSocketHandler((WebSocketChannel ws, String? protocol) {
    final nonce = base64UrlEncode(ChorusSecurity.randomBytes(16));
    ws.sink.add(jsonEncode({
      'type': 'CHALLENGE',
      'nonce': nonce,
      'roomId': roomId,
      'roomName': 'Benchmark Room',
    }));

    ws.stream.listen((dynamic msg) async {
      if (msg is! String) return;
      final data = jsonDecode(msg) as Map<String, dynamic>;
      if (data['type'] == 'AUTH_RESPONSE') {
        final ok = await ChorusSecurity.verifyAuthProof(
          providedProofB64: data['proof'] as String,
          expectedCredential: qrSecret,
          challengeNonce: nonce,
          roomId: roomId,
          deviceId: data['id'] as String,
        );
        if (!ok) {
          ws.sink.close();
          return;
        }
        final wrapped = await ChorusSecurity.wrapSessionSecrets(
          clientPublicKeyB64: data['clientPubKey'] as String,
          roomId: roomId,
          secretsJson: {'audioKey': base64UrlEncode(rawAudioKey)},
        );
        activeSockets.add(ws);
        ws.sink.add(jsonEncode({
          'type': 'AUTH_OK',
          'roomId': roomId,
          'hostPubKey': wrapped.hostPublicKeyB64,
          'wrappedSecrets': wrapped.encryptedPayloadB64,
        }));
      } else if (data.containsKey('enc')) {
        final clear = await ChorusSecurity.decryptControlMessage(msg, sessionKey, roomId);
        if (clear != null && clear['type'] == 'PING') {
          final pong = await ChorusSecurity.encryptControlMessage(
            {
              'type': 'PONG',
              'clientSendMs': clear['clientSendMs'],
              'hostTimeMs': DateTime.now().millisecondsSinceEpoch,
            },
            sessionKey,
            roomId,
          );
          ws.sink.add(pong);
        }
      }
    });
  });

  final server = await shelf_io.serve(wsHandler, InternetAddress.loopbackIPv4, 0);
  final port = server.port;

  final handshakeWatch = Stopwatch()..start();
  final clients = <WebSocketChannel>[];
  final rttSamplesMs = <int>[];
  int decryptedAudioFrames = 0;
  int failedDecryptions = 0;
  final connectedCompleter = Completer<void>();
  int authedCount = 0;

  for (int i = 0; i < targetClients; i++) {
    final devId = 'bench-node-$i';
    final kp = await ChorusSecurity.generateEcdhKeyPair();
    final pub = await kp.extractPublicKey();
    SecretKey? clientKey;

    final ch = WebSocketChannel.connect(Uri.parse('ws://127.0.0.1:$port'));
    clients.add(ch);

    ch.stream.listen((dynamic msg) async {
      if (msg is List<int>) {
        if (clientKey == null) return;
        final plain = await ChorusSecurity.decryptAudioPacket(
          packet: Uint8List.fromList(msg),
          sessionKey: clientKey!,
          expectedRoutingTag: routingTag,
        );
        if (plain != null) {
          decryptedAudioFrames++;
        } else {
          failedDecryptions++;
        }
        return;
      }

      if (msg is String) {
        final map = jsonDecode(msg) as Map<String, dynamic>;
        if (map['type'] == 'CHALLENGE') {
          final proof = await ChorusSecurity.computeAuthProof(
            credential: qrSecret,
            challengeNonce: map['nonce'] as String,
            roomId: roomId,
            deviceId: devId,
          );
          ch.sink.add(jsonEncode({
            'type': 'AUTH_RESPONSE',
            'id': devId,
            'authMode': 'qr',
            'proof': proof,
            'clientPubKey': base64UrlEncode(pub.bytes),
          }));
        } else if (map['type'] == 'AUTH_OK') {
          final unwrapped = await ChorusSecurity.unwrapSessionSecrets(
            clientKeyPair: kp,
            hostPublicKeyB64: map['hostPubKey'] as String,
            encryptedPayloadB64: map['wrappedSecrets'] as String,
            roomId: roomId,
          );
          clientKey = SecretKey(base64Url.decode(unwrapped!['audioKey'] as String));
          authedCount++;
          if (authedCount == targetClients && !connectedCompleter.isCompleted) {
            connectedCompleter.complete();
          }
          // Send clock sync PING
          final pingCipher = await ChorusSecurity.encryptControlMessage(
            {'type': 'PING', 'clientSendMs': DateTime.now().millisecondsSinceEpoch},
            clientKey!,
            roomId,
          );
          ch.sink.add(pingCipher);
        } else if (map.containsKey('enc') && clientKey != null) {
          final clear = await ChorusSecurity.decryptControlMessage(msg, clientKey!, roomId);
          if (clear != null && clear['type'] == 'PONG') {
            final rtt = DateTime.now().millisecondsSinceEpoch - (clear['clientSendMs'] as int);
            rttSamplesMs.add(max<int>(0, rtt));
          }
        }
      }
    });
  }

  await connectedCompleter.future.timeout(const Duration(seconds: 20));
  handshakeWatch.stop();

  // Stream 40 encrypted 880-byte audio frames (~400ms of live audio) across all N clients
  final sampleFrame = ChorusSecurity.randomBytes(896);
  for (int f = 0; f < 40; f++) {
    final sealed = await ChorusSecurity.encryptAudioPacket(
      plainFrame: sampleFrame,
      sessionKey: sessionKey,
      roomRoutingTag: routingTag,
    );
    serverEncryptedSent++;
    for (final ws in activeSockets) {
      ws.sink.add(sealed);
    }
    await Future.delayed(const Duration(milliseconds: 10));
  }

  await Future.delayed(const Duration(milliseconds: 350));
  final peakRssMb = ProcessInfo.currentRss / (1024 * 1024);

  final avgRtt = rttSamplesMs.isEmpty
      ? 0.0
      : rttSamplesMs.reduce((a, b) => a + b) / rttSamplesMs.length;
  final maxRtt = rttSamplesMs.isEmpty ? 0 : rttSamplesMs.reduce(max);
  final expectedFrames = serverEncryptedSent * targetClients;

  stdout.writeln('\n| Metric | Result ($targetClients Encrypted Clients) |');
  stdout.writeln('| :--- | :--- |');
  stdout.writeln('| X25519 + HMAC Handshake Total Time | ${handshakeWatch.elapsedMilliseconds} ms |');
  stdout.writeln('| Clock-Sync RTT (Avg / Max) | ${avgRtt.toStringAsFixed(1)} ms / $maxRtt ms |');
  stdout.writeln('| Encrypted Audio Frames Delivered | $decryptedAudioFrames / $expectedFrames |');
  stdout.writeln('| Failed AEAD Decryptions | $failedDecryptions |');
  stdout.writeln('| Process RSS Memory (Baseline -> Peak) | ${baselineRssMb.toStringAsFixed(1)} MB -> ${peakRssMb.toStringAsFixed(1)} MB |');

  for (final ch in clients) {
    await ch.sink.close();
  }
  await server.close(force: true);
}

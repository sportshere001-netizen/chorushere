import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/chorus_models.dart';
import 'app_logger.dart';
import 'native_bridge.dart';
import 'security_service.dart';

class _PendingApprovalRecord {
  final PendingJoinRequest request;
  final WebSocketChannel ws;
  final String clientPubKeyB64;
  final JsonMap authData;
  final Timer timeoutTimer;

  _PendingApprovalRecord({
    required this.request,
    required this.ws,
    required this.clientPubKeyB64,
    required this.authData,
    required this.timeoutTimer,
  });
}

class HostEngine extends ChangeNotifier {
  static const int wsHttpPort = 8765;
  static const int discoveryUdpPort = 8766;
  static const int liveAudioUdpPort = 8767;
  static const int maxDirectHostDownloads = 6;
  static const int maxPeers = 100;
  static const int maxPendingUnauthed = 30;
  static const int maxControlPayloadBytes = 32768;

  static const int frameTypeSystemAudio = 1;
  static const int frameTypeMicVoice = 2;
  static const int plainAudioHeaderBytes = 16;
  static const int maxPcmPayloadBytes = 1280;

  static const Map<String, String> _securityHeaders = {
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'no-referrer',
  };

  final String hostInstanceId = const Uuid().v4();
  final SecurityRateLimiter rateLimiter = SecurityRateLimiter();

  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  StreamSubscription<Uint8List>? _systemAudioSub;

  Future<void> _audioEncryptChain = Future<void>.value();
  int _queuedAudioEncrypts = 0;

  // Continuous sample-accurate clock for zero-jitter Cast & Mic streams
  int _liveStreamAnchorHostMs = 0;
  int _liveSamplesSent = 0;
  int _lastLiveChunkWallMs = 0;
  bool _castPausedForHostMic = false;

  String roomId = '';
  String manualPin = '';
  String qrSecret = '';
  String _httpAuthToken = '';
  Uint8List _roomAudioKeyBytes = Uint8List(32);
  SecretKey? _roomAudioKey;
  Uint8List _roomRoutingTag = Uint8List(4);
  bool requireHostApprovalForPin = true;

  final Map<String, String> _reconnectTokens = {};
  final Map<String, _PendingApprovalRecord> _pendingApprovals = {};
  final Map<WebSocketChannel, String> _admittedSocketToPeerId = {};
  final Map<String, NonceReplayGuard> _peerReplayGuards = {};
  final Map<String, int> _peerLastSeenMs = {};
  final Map<String, int> _peerRttMs = {};
  int _activeUnauthedCount = 0;

  int encryptedPacketsSent = 0;
  int droppedInvalidPackets = 0;

  String roomName = 'Living Room';
  String localIp = '';
  List<String> detectedLanIps = [];
  String? hostSelfPeerId;

  String? hotspotSsid;
  String? hotspotPass;
  bool lastHotspotNeedsLocation = false;
  bool get hasOfflineHotspot => hotspotSsid != null && hotspotSsid!.isNotEmpty;

  double masterVolume = 0.72;
  bool globalMuted = false;
  int maxRoomLatencyMs = 20;
  int _stateSeq = 0;
  String? latestNotification;

  final List<PlaylistTrack> playlist = [];
  int currentTrackIndex = -1;
  String? currentTrackPath;
  String currentTrackName = 'No track selected';
  String? _savedTrackNameBeforeLive;
  String? lastError;
  int trackVersion = 0;
  int _audioSeq = 0;

  bool isRunning = false;
  bool isPlaying = false;
  bool isLiveSystemBroadcast = false;
  int lastKnownPosMs = 0;
  int lastStateHostTimeMs = 0;
  String? activeSpeakerId;

  final Map<String, WebSocketChannel> _sockets = {};
  final Map<String, ConnectedPeer> peers = {};
  Timer? _heartbeatTimer;
  Timer? _beaconTimer;
  Timer? _notifClearTimer;

  bool get hasValidLanIp =>
      localIp.isNotEmpty && localIp != '127.0.0.1' && localIp != '0.0.0.0';

  List<PendingJoinRequest> get pendingRequests =>
      _pendingApprovals.values.map((r) => r.request).toList();

  List<ConnectedPeer> get micRequestingPeers =>
      peers.values.where((p) => p.micRequested && !p.micAllowed).toList();

  int get activeRelayCount =>
      peers.values.where((p) => p.relayUrl != null && p.relayUrl!.isNotEmpty).length;

  void setRequireHostApproval(bool value) {
    requireHostApprovalForPin = value;
    _sendDiscoveryBeacon();
    notifyListeners();
  }

  void _pushHostNotification(String message) {
    latestNotification = message;
    AppLogger.info('HOST', message);
    _notifClearTimer?.cancel();
    _notifClearTimer = Timer(const Duration(seconds: 7), () {
      latestNotification = null;
      notifyListeners();
    });
    notifyListeners();
  }

  void selectLanIp(String ip) {
    if (detectedLanIps.contains(ip)) {
      localIp = ip;
      _sendDiscoveryBeacon();
      notifyListeners();
    }
  }

  Future<bool> startOfflineHotspotAndRoom(String name) async {
    lastError = null;
    lastHotspotNeedsLocation = false;
    notifyListeners();

    final res = await NativeBridge.startLocalHotspotDetailed();
    if (!res.ok || res.ssid.isEmpty) {
      lastHotspotNeedsLocation = res.needsLocationService;
      lastError = res.error ??
          'Could not create in-app hotspot. Tap "Open Phone Hotspot Settings", enable Mobile Hotspot, then tap "Start Room on Current Wi-Fi".';
      AppLogger.warn('HOST', lastError!);
      notifyListeners();
      return false;
    }

    hotspotSsid = res.ssid;
    hotspotPass = res.pass;
    String apIp = res.apIp;

    for (int i = 0; i < 12 && !ChorusSecurity.isValidPrivateLanIp(apIp); i++) {
      await Future.delayed(const Duration(milliseconds: 350));
      apIp = await NativeBridge.getHotspotApIp();
    }

    final ok = await startRoom(name, isHotspotMode: true, forcedIp: apIp);
    if (ok) {
      _pushHostNotification(
        'Offline Hotspot "${hotspotSsid!}" active ($localIp) — scan QR to join!',
      );
    } else {
      await NativeBridge.stopLocalHotspot();
      hotspotSsid = null;
      hotspotPass = null;
      notifyListeners();
    }
    return ok;
  }

  Future<bool> startRoom(
    String name, {
    bool isHotspotMode = false,
    String forcedIp = '',
  }) async {
    if (isRunning) return true;
    lastError = null;
    lastHotspotNeedsLocation = false;
    try {
      if (isHotspotMode) {
        await NativeBridge.unbindWifiNetwork();
      } else {
        await NativeBridge.bindWifiNetwork();
      }

      roomName = ChorusSecurity.sanitizeLabel(name, fallback: 'ChorusHere Room');
      roomId = ChorusSecurity.generateRoomId();
      manualPin = ChorusSecurity.generateSixDigitPin();
      qrSecret = ChorusSecurity.generateQrSecret();
      _httpAuthToken = ChorusSecurity.generateHighEntropyToken();
      _roomAudioKeyBytes = ChorusSecurity.randomBytes(32);
      _roomAudioKey = SecretKey(_roomAudioKeyBytes);
      _roomRoutingTag = await ChorusSecurity.deriveRoomRoutingTag(roomId);
      rateLimiter.reset();
      _reconnectTokens.clear();
      _peerReplayGuards.clear();
      _peerLastSeenMs.clear();
      _peerRttMs.clear();
      encryptedPacketsSent = 0;
      droppedInvalidPackets = 0;

      await refreshLanIps(preferIp: forcedIp);

      if (!hasValidLanIp) {
        lastError =
            'No local Wi-Fi or Hotspot IP found. Turn ON Wi-Fi or Mobile Hotspot, then try again.';
        AppLogger.warn('HOST', lastError!);
        notifyListeners();
        return false;
      }

      _server = await shelf_io.serve(_rootHttpHandler, InternetAddress.anyIPv4, wsHttpPort);

      try {
        _udpSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        _udpSocket!.broadcastEnabled = true;
      } catch (e) {
        AppLogger.warn('HOST', 'UDP broadcast bind warning: $e');
      }

      isRunning = true;
      AppLogger.info('HOST', 'Started encrypted room "$roomName" ($roomId) at $localIp:$wsHttpPort');

      _beaconTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
        _sendDiscoveryBeacon();
      });
      _sendDiscoveryBeacon();

      _heartbeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _broadcastStateHeartbeat();
        _pruneDeadPeers();
      });

      notifyListeners();
      return true;
    } catch (e) {
      lastError = 'Could not start room (port $wsHttpPort may already be in use).';
      AppLogger.error('HOST', 'Failed to start room', e);
      notifyListeners();
      return false;
    }
  }

  void _pruneDeadPeers() {
    final now = _nowMs();
    final staleIds = <String>[];
    for (final entry in _peerLastSeenMs.entries) {
      if (entry.key == hostSelfPeerId) continue;
      if (now - entry.value > 35000) staleIds.add(entry.key);
    }
    for (final id in staleIds) {
      AppLogger.warn('NET', 'Pruned silent/disconnected peer $id');
      try {
        _sockets[id]?.sink.close();
      } catch (_) {}
      _removePeer(id);
    }
  }

  FutureOr<Response> _rootHttpHandler(Request request) {
    final connInfo = request.context['shelf.io.connection_info'] as HttpConnectionInfo?;
    final remoteIp = connInfo?.remoteAddress.address ?? 'unknown';

    if (rateLimiter.isLockedOut(remoteIp)) {
      AppLogger.warn('SEC', 'Blocked locked-out IP $remoteIp');
      return Response(
        429,
        body: 'Too many failed auth attempts. Locked for 5 minutes.',
        headers: _securityHeaders,
      );
    }

    if (request.url.path == 'audio') {
      if (request.method != 'GET' && request.method != 'HEAD') {
        return Response(405, body: 'Method Not Allowed', headers: _securityHeaders);
      }
      return _httpAudioHandler(request, remoteIp);
    }

    // Default-deny non-WebSocket HTTP probes on root/unknown paths with strict headers
    final isWsUpgrade = (request.headers['upgrade'] ?? '').toLowerCase() == 'websocket';
    if (!isWsUpgrade) {
      return Response(404, body: 'Not Found', headers: _securityHeaders);
    }

    if (peers.length >= maxPeers && !rateLimiter.isExempt(remoteIp)) {
      return Response(
        503,
        body: 'Room is at maximum capacity ($maxPeers devices).',
        headers: _securityHeaders,
      );
    }
    if (_activeUnauthedCount >= maxPendingUnauthed && !rateLimiter.isExempt(remoteIp)) {
      return Response(
        429,
        body: 'Too many simultaneous join attempts. Retry shortly.',
        headers: _securityHeaders,
      );
    }

    final wsUpgrade = webSocketHandler((WebSocketChannel ws, String? protocol) {
      _attachWebSocketSession(ws, remoteIp);
    });
    return wsUpgrade(request);
  }

  void _attachWebSocketSession(WebSocketChannel ws, String remoteIp) {
    if (!rateLimiter.tryAcquireUnauthedSlot(remoteIp)) {
      AppLogger.warn('SEC', 'Blocked per-IP unauthenticated socket flood from $remoteIp');
      try {
        ws.sink.add(jsonEncode({'type': 'ERROR', 'msg': 'Too many pending attempts. Retry shortly.'}));
        ws.sink.close();
      } catch (_) {}
      return;
    }

    _activeUnauthedCount++;
    final challengeNonce = base64UrlEncode(ChorusSecurity.randomBytes(16));
    bool handshakeSlotReleased = false;
    Future<void> msgChain = Future<void>.value();

    Timer? authTimeout = Timer(const Duration(seconds: 8), () {
      final admittedId = _admittedSocketToPeerId[ws];
      final isPending = _pendingApprovals.values.any((r) => r.ws == ws);
      if (admittedId == null && !isPending) {
        AppLogger.warn('SEC', 'Closed unauthenticated socket from $remoteIp (8s timeout)');
        ws.sink.close();
      }
    });

    void releaseUnauthedSlot() {
      if (!handshakeSlotReleased) {
        handshakeSlotReleased = true;
        authTimeout?.cancel();
        authTimeout = null;
        _activeUnauthedCount = max<int>(0, _activeUnauthedCount - 1);
        rateLimiter.releaseUnauthedSlot(remoteIp);
      }
    }

    try {
      ws.sink.add(jsonEncode({
        'type': 'CHALLENGE',
        'nonce': challengeNonce,
        'roomId': roomId,
        'roomName': roomName,
      }));
    } catch (_) {
      releaseUnauthedSlot();
      return;
    }

    ws.stream.listen(
      (dynamic message) {
        final admittedId = _admittedSocketToPeerId[ws];
        if (admittedId != null) _peerLastSeenMs[admittedId] = _nowMs();

        if (message is List<int>) {
          if (admittedId != null && activeSpeakerId == admittedId && _roomAudioKey != null) {
            final guard = _peerReplayGuards[admittedId];
            ChorusSecurity.decryptAudioPacket(
              packet: Uint8List.fromList(message),
              sessionKey: _roomAudioKey!,
              expectedRoutingTag: _roomRoutingTag,
              replayGuard: guard,
            ).then((plain) {
              if (plain == null) {
                droppedInvalidPackets++;
                return;
              }
              _sliceAndDistributePcm(plain, frameTypeMicVoice, excludePeerId: admittedId);
            });
          } else {
            droppedInvalidPackets++;
          }
          return;
        }

        if (message is String) {
          if (message.length > maxControlPayloadBytes) {
            droppedInvalidPackets++;
            ws.sink.close();
            return;
          }

          msgChain = msgChain.then((_) async {
            final liveAdmittedId = _admittedSocketToPeerId[ws];
            if (liveAdmittedId == null) {
              await _handleUnauthedMessage(
                ws: ws,
                rawText: message,
                remoteIp: remoteIp,
                challengeNonce: challengeNonce,
                onReleaseSlot: releaseUnauthedSlot,
              );
            } else {
              final key = _roomAudioKey;
              if (key == null) return;
              final guard = _peerReplayGuards[liveAdmittedId];
              final decrypted = await ChorusSecurity.decryptControlMessage(
                message,
                key,
                roomId,
                replayGuard: guard,
              );
              if (decrypted == null) {
                droppedInvalidPackets++;
                return;
              }
              await _handleEncryptedClientMessage(ws, decrypted, liveAdmittedId);
            }
          });
        }
      },
      onDone: () {
        releaseUnauthedSlot();
        final id = _admittedSocketToPeerId[ws];
        _cancelPendingBySocket(ws);
        if (id != null && _sockets[id] == ws) _removePeer(id);
      },
      onError: (Object err) {
        AppLogger.warn('NET', 'Socket error from $remoteIp: $err');
        releaseUnauthedSlot();
        final id = _admittedSocketToPeerId[ws];
        _cancelPendingBySocket(ws);
        if (id != null && _sockets[id] == ws) _removePeer(id);
      },
    );
  }

  Future<void> _handleUnauthedMessage({
    required WebSocketChannel ws,
    required String rawText,
    required String remoteIp,
    required String challengeNonce,
    required VoidCallback onReleaseSlot,
  }) async {
    JsonMap data;
    try {
      data = jsonDecode(rawText) as JsonMap;
    } catch (_) {
      rateLimiter.recordFailure(remoteIp);
      ws.sink.close();
      return;
    }
    if (data['type'] != 'AUTH_RESPONSE') {
      ws.sink.close();
      return;
    }

    final peerId = ChorusSecurity.sanitizeLabel(data['id']?.toString(), fallback: '', maxLen: 64);
    final authMode = (data['authMode'] ?? '').toString();
    final proof = (data['proof'] ?? '').toString();
    final clientPubKeyB64 = (data['clientPubKey'] ?? '').toString();

    if (peerId.isEmpty || proof.isEmpty || clientPubKeyB64.isEmpty) {
      rateLimiter.recordFailure(remoteIp);
      ws.sink.add(jsonEncode({'type': 'ERROR', 'msg': 'Malformed authentication request.'}));
      ws.sink.close();
      return;
    }

    String? expectedCredential;
    if (authMode == 'qr') {
      expectedCredential = qrSecret;
    } else if (authMode == 'pin') {
      expectedCredential = manualPin;
    } else if (authMode == 'reconnect') {
      expectedCredential = _reconnectTokens[peerId];
    }

    if (expectedCredential == null) {
      rateLimiter.recordFailure(remoteIp);
      ws.sink.add(jsonEncode({'type': 'ERROR', 'msg': 'Session expired. Rejoin with QR or PIN.'}));
      ws.sink.close();
      return;
    }

    final validProof = await ChorusSecurity.verifyAuthProof(
      providedProofB64: proof,
      expectedCredential: expectedCredential,
      challengeNonce: challengeNonce,
      roomId: roomId,
      deviceId: peerId,
    );

    if (!validProof) {
      rateLimiter.recordFailure(remoteIp);
      ws.sink.add(jsonEncode({
        'type': 'ERROR',
        'msg': authMode == 'pin' ? 'Incorrect 6-digit Room PIN.' : 'Invalid QR credentials.',
      }));
      ws.sink.close();
      return;
    }

    rateLimiter.recordSuccess(remoteIp);
    onReleaseSlot();

    final isSelf = peerId == hostSelfPeerId || remoteIp == '127.0.0.1';
    if (authMode == 'pin' && requireHostApprovalForPin && !isSelf) {
      final req = PendingJoinRequest(
        id: peerId,
        name: ChorusSecurity.sanitizeLabel(data['name']?.toString()),
        platform: ChorusSecurity.sanitizeLabel(data['platform']?.toString(), fallback: 'DEVICE', maxLen: 16),
        remoteIp: remoteIp,
        outputName: ChorusSecurity.sanitizeLabel(data['outputName']?.toString(), fallback: 'Speaker', maxLen: 40),
        requestedAt: DateTime.now(),
      );

      final timer = Timer(const Duration(seconds: 60), () {
        rejectPendingPeer(peerId, reason: 'Host approval timed out (60s).');
      });

      _pendingApprovals[peerId] = _PendingApprovalRecord(
        request: req,
        ws: ws,
        clientPubKeyB64: clientPubKeyB64,
        authData: data,
        timeoutTimer: timer,
      );

      ws.sink.add(jsonEncode({
        'type': 'PENDING_APPROVAL',
        'msg': 'PIN verified! Waiting for Host to tap Admit...',
      }));
      _pushHostNotification('${req.name} ($remoteIp) wants to join — tap Admit below');
      notifyListeners();
      return;
    }

    await _completePeerAdmission(
      peerId: peerId,
      remoteIp: remoteIp,
      ws: ws,
      clientPubKeyB64: clientPubKeyB64,
      data: data,
    );
  }

  Future<void> admitPendingPeer(String peerId) async {
    final record = _pendingApprovals.remove(peerId);
    if (record == null) return;
    record.timeoutTimer.cancel();
    await _completePeerAdmission(
      peerId: peerId,
      remoteIp: record.request.remoteIp,
      ws: record.ws,
      clientPubKeyB64: record.clientPubKeyB64,
      data: record.authData,
    );
    notifyListeners();
  }

  void rejectPendingPeer(String peerId, {String reason = 'Join request declined by Host.'}) {
    final record = _pendingApprovals.remove(peerId);
    if (record == null) return;
    record.timeoutTimer.cancel();
    try {
      record.ws.sink.add(jsonEncode({'type': 'ERROR', 'msg': reason}));
      record.ws.sink.close();
    } catch (_) {}
    notifyListeners();
  }

  void _cancelPendingBySocket(WebSocketChannel ws) {
    final keysToRemove = <String>[];
    for (final entry in _pendingApprovals.entries) {
      if (entry.value.ws == ws) {
        entry.value.timeoutTimer.cancel();
        keysToRemove.add(entry.key);
      }
    }
    for (final k in keysToRemove) {
      _pendingApprovals.remove(k);
    }
    _admittedSocketToPeerId.remove(ws);
  }

  Future<void> _completePeerAdmission({
    required String peerId,
    required String remoteIp,
    required WebSocketChannel ws,
    required String clientPubKeyB64,
    required JsonMap data,
  }) async {
    final oldSocket = _sockets[peerId];
    if (oldSocket != null && oldSocket != ws) {
      _admittedSocketToPeerId.remove(oldSocket);
      try {
        await oldSocket.sink.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }

    final outName = ChorusSecurity.sanitizeLabel(data['outputName']?.toString(), fallback: 'Speaker', maxLen: 40);
    final outType = ChorusSecurity.sanitizeLabel(data['outputType']?.toString(), fallback: 'builtin', maxLen: 16);
    final hwLatency = ((data['hardwareLatencyMs'] as num?)?.toInt() ?? 20).clamp(0, 500);
    final peerName = ChorusSecurity.sanitizeLabel(data['name']?.toString());
    final peerPlatform = ChorusSecurity.sanitizeLabel(data['platform']?.toString(), fallback: 'DEVICE', maxLen: 16);

    final reconnectToken = _reconnectTokens[peerId] ?? ChorusSecurity.generateHighEntropyToken();
    _reconnectTokens[peerId] = reconnectToken;

    final wrapped = await ChorusSecurity.wrapSessionSecrets(
      clientPublicKeyB64: clientPubKeyB64,
      roomId: roomId,
      secretsJson: {
        'audioKey': base64UrlEncode(_roomAudioKeyBytes),
        'httpToken': _httpAuthToken,
        'reconnectToken': reconnectToken,
      },
    );

    _sockets[peerId] = ws;
    _admittedSocketToPeerId[ws] = peerId;
    _peerReplayGuards[peerId] = NonceReplayGuard();
    _peerLastSeenMs[peerId] = _nowMs();

    final prevPeer = peers[peerId];
    peers[peerId] = ConnectedPeer(
      id: peerId,
      name: peerName,
      platform: peerPlatform,
      remoteIp: remoteIp,
      batteryLevel: ((data['batteryLevel'] as num?)?.toInt() ?? 100).clamp(0, 100),
      isCharging: data['isCharging'] == true,
      canRelay: data['canRelay'] == true,
      outputName: outName,
      outputType: outType,
      hardwareLatencyMs: hwLatency,
      hostTrimMs: prevPeer?.hostTrimMs ?? 0,
      hostVolume: prevPeer?.hostVolume ?? 1.0,
      hostMuted: prevPeer?.hostMuted ?? false,
      hostStereoMode: prevPeer?.hostStereoMode ?? StereoMode.stereo,
    );

    AppLogger.info('SEC', 'Admitted $peerName ($remoteIp) via X25519 + ChaCha20-Poly1305');

    _recalculateDynamicRoomLatency(
      triggerReason: peerId == hostSelfPeerId ? null : '$peerName connected ($outName)',
    );

    ws.sink.add(jsonEncode({
      'type': 'AUTH_OK',
      'roomId': roomId,
      'roomName': roomName,
      'hostPubKey': wrapped.hostPublicKeyB64,
      'wrappedSecrets': wrapped.encryptedPayloadB64,
      'trackName': currentTrackName,
      'trackVersion': trackVersion,
      'localPath': peerId == hostSelfPeerId ? currentTrackPath : null,
      'downloadUrl': currentTrackPath != null ? _assignBalancedDownloadUrl(peerId) : null,
      'playbackState': _currentPlaybackStateString(),
      'posMs': currentEstimatedPosMs(),
      'hostTimeMs': _nowMs(),
      'masterVolume': masterVolume,
      'globalMuted': globalMuted,
      'maxRoomLatencyMs': maxRoomLatencyMs,
      'stateSeq': _stateSeq,
    }));

    _broadcastPeers();
    notifyListeners();
  }

  Future<void> _handleEncryptedClientMessage(
    WebSocketChannel ws,
    JsonMap data,
    String currentPeerId,
  ) async {
    final type = data['type'];

    if (type == 'PING') {
      await _sendEncryptedJson(ws, {
        'type': 'PONG',
        'clientSendMs': data['clientSendMs'],
        'hostTimeMs': _nowMs(),
      });
    } else if (type == 'OUTPUT_CHANGED') {
      final p = peers[currentPeerId];
      if (p != null) {
        final newName = ChorusSecurity.sanitizeLabel(data['outputName']?.toString(), fallback: 'Speaker', maxLen: 40);
        final newType = ChorusSecurity.sanitizeLabel(data['outputType']?.toString(), fallback: 'builtin', maxLen: 16);
        final newLat = ((data['hardwareLatencyMs'] as num?)?.toInt() ?? 20).clamp(0, 500);
        final rtt = (data['rttMs'] as num?)?.toInt();
        if (rtt != null) _peerRttMs[currentPeerId] = rtt.clamp(0, 200);
        final changed = p.outputName != newName || p.hardwareLatencyMs != newLat;
        p.outputName = newName;
        p.outputType = newType;
        p.hardwareLatencyMs = newLat;
        if (changed) {
          _recalculateDynamicRoomLatency(
            triggerReason: '${p.name} switched to $newName (+${newLat}ms)',
          );
          _broadcastPeers();
          notifyListeners();
        }
      }
    } else if (type == 'HEALTH_UPDATE') {
      final p = peers[currentPeerId];
      if (p != null) {
        p.batteryLevel = ((data['batteryLevel'] as num?)?.toInt() ?? p.batteryLevel).clamp(0, 100);
        p.isCharging = data['isCharging'] == true;
        p.canRelay = data['canRelay'] == true;
        final rtt = (data['rttMs'] as num?)?.toInt();
        if (rtt != null) {
          _peerRttMs[currentPeerId] = rtt.clamp(0, 200);
          _recalculateDynamicRoomLatency();
        }
        notifyListeners();
      }
    } else if (type == 'RELAY_READY') {
      final p = peers[currentPeerId];
      if (p != null) {
        final validated = ChorusSecurity.validatePrivateRelayUrl(
          rawUrl: data['relayUrl']?.toString(),
          expectedPeerIp: p.remoteIp,
          expectedToken: _httpAuthToken,
        );
        if (validated != null) {
          p.relayUrl = validated;
          notifyListeners();
        } else {
          droppedInvalidPackets++;
          AppLogger.warn('SEC', 'Blocked invalid/SSRF relay URL from ${p.remoteIp}');
        }
      }
    } else if (type == 'MIC_REQUEST') {
      peers[currentPeerId]?.micRequested = true;
      if (currentPeerId == hostSelfPeerId) {
        await setMicPermission(currentPeerId, true);
        return;
      }
      _pushHostNotification('${peers[currentPeerId]?.name ?? "A guest"} is asking to speak — tap Allow Mic');
      _broadcastPeers();
      notifyListeners();
    } else if (type == 'MIC_STOP') {
      if (activeSpeakerId == currentPeerId) {
        activeSpeakerId = null;
        _resetLiveClock();
        _broadcastEncryptedJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
        if (currentPeerId == hostSelfPeerId) await _resumeCastIfPausedForHostMic();
      }
      peers[currentPeerId]?.micRequested = false;
      peers[currentPeerId]?.micAllowed = false;
      _broadcastPeers();
      notifyListeners();
    }
  }

  Future<Response> _httpAudioHandler(Request request, String remoteIp) async {
    final providedToken = request.url.queryParameters['token'] ?? '';
    final authorized = providedToken.isNotEmpty &&
        ChorusSecurity.constantTimeEquals(
          utf8.encode(providedToken),
          utf8.encode(_httpAuthToken),
        );

    if (!authorized) {
      rateLimiter.recordFailure(remoteIp);
      AppLogger.warn('SEC', 'Blocked unauthorized /audio request from $remoteIp');
      return Response.forbidden('Unauthorized', headers: _securityHeaders);
    }

    if (currentTrackPath == null) {
      return Response.notFound('No active track', headers: _securityHeaders);
    }

    final file = File(currentTrackPath!);
    if (!await file.exists()) {
      return Response.notFound('File missing', headers: _securityHeaders);
    }
    final totalLength = await file.length();
    if (totalLength <= 0) {
      return Response(416, body: 'Range Not Satisfiable', headers: _securityHeaders);
    }

    final rangeHeader = request.headers['range'];
    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring(6).split(',').first.trim();
      final parts = spec.split('-');
      if (parts.length != 2) {
        return Response(
          416,
          body: 'Invalid Range',
          headers: {..._securityHeaders, 'Content-Range': 'bytes */$totalLength'},
        );
      }

      final start = int.tryParse(parts[0].trim());
      final parsedEnd = parts[1].trim().isEmpty
          ? totalLength - 1
          : int.tryParse(parts[1].trim());

      if (start == null || parsedEnd == null || start < 0 || start >= totalLength || parsedEnd < start) {
        return Response(
          416,
          body: 'Range Not Satisfiable',
          headers: {..._securityHeaders, 'Content-Range': 'bytes */$totalLength'},
        );
      }

      final clampedEnd = min<int>(parsedEnd, totalLength - 1);
      return Response(
        206,
        body: request.method == 'HEAD' ? null : file.openRead(start, clampedEnd + 1),
        headers: {
          ..._securityHeaders,
          'Content-Type': 'audio/mpeg',
          'Accept-Ranges': 'bytes',
          'Content-Range': 'bytes $start-$clampedEnd/$totalLength',
          'Content-Length': '${clampedEnd - start + 1}',
        },
      );
    }

    return Response.ok(
      request.method == 'HEAD' ? null : file.openRead(),
      headers: {
        ..._securityHeaders,
        'Content-Type': 'audio/mpeg',
        'Accept-Ranges': 'bytes',
        'Content-Length': '$totalLength',
      },
    );
  }

  Future<void> refreshLanIps({String preferIp = ''}) async {
    final scored = <(int, String)>[];
    final seen = <String>{};

    if (ChorusSecurity.isValidPrivateLanIp(preferIp)) {
      seen.add(preferIp);
      scored.add((200, preferIp));
    }

    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        final lowerName = iface.name.toLowerCase();
        final isVirtual = lowerName.contains('vethernet') ||
            lowerName.contains('wsl') ||
            lowerName.contains('vmware') ||
            lowerName.contains('virtual') ||
            lowerName.contains('vbox') ||
            lowerName.contains('docker') ||
            lowerName.contains('tailscale') ||
            lowerName.contains('tun') ||
            lowerName.contains('rmnet') ||
            lowerName.contains('ccmni');

        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (!ChorusSecurity.isValidPrivateLanIp(ip) || seen.contains(ip)) continue;
          seen.add(ip);

          int score = 50;
          if (isVirtual) score -= 40;
          if (lowerName.contains('ap') ||
              lowerName.contains('swlan') ||
              lowerName.contains('softap') ||
              lowerName.contains('local area connection*')) {
            score += 80;
          } else if (lowerName.contains('wi-fi') ||
              lowerName.contains('wifi') ||
              lowerName.contains('wlan')) {
            score += 40;
          }
          if (ip.startsWith('192.168.49.') ||
              ip.startsWith('192.168.43.') ||
              ip.startsWith('192.168.137.')) {
            score += 50;
          } else if (ip.startsWith('192.168.')) {
            score += 20;
          }
          scored.add((score, ip));
        }
      }
    } catch (e) {
      AppLogger.warn('NET', 'Failed enumerating interfaces: $e');
    }

    try {
      final wifiIp = await NetworkInfo().getWifiIP();
      if (ChorusSecurity.isValidPrivateLanIp(wifiIp) && !seen.contains(wifiIp)) {
        seen.add(wifiIp!);
        scored.add((95, wifiIp));
      }
    } catch (_) {}

    scored.sort((a, b) => b.$1.compareTo(a.$1));
    detectedLanIps = scored.map((e) => e.$2).toList();
    localIp = detectedLanIps.isNotEmpty ? detectedLanIps.first : '';
    notifyListeners();
  }

  void _recalculateDynamicRoomLatency({String? triggerReason}) {
    int maxLat = 20;
    for (final p in peers.values) {
      final halfRtt = (_peerRttMs[p.id] ?? 0) ~/ 2;
      final peerDelay = p.totalLatencyMs + halfRtt;
      if (peerDelay > maxLat) maxLat = peerDelay;
    }
    final changed = maxLat != maxRoomLatencyMs;
    maxRoomLatencyMs = maxLat.clamp(20, 480);

    if (triggerReason != null) {
      _pushHostNotification('$triggerReason • Dynamic Sync Target: ${maxRoomLatencyMs}ms');
    }
    if (changed || triggerReason != null) {
      _broadcastStateHeartbeat();
    }
  }

  void broadcastSyncClick() {
    if (!isRunning) return;
    final int playAtHostMs = _nowMs() + max<int>(550, maxRoomLatencyMs + 280);
    _broadcastEncryptedJson({'type': 'SYNC_CLICK', 'playAtHostMs': playAtHostMs});
    _pushHostNotification('Fired Acoustic Sync Test Pulse across ${peers.length} device(s)');
  }

  void setMasterVolume(double vol) {
    masterVolume = vol.clamp(0.0, 1.0);
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  void setGlobalMuted(bool muted) {
    globalMuted = muted;
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  void setPeerVolume(String peerId, double vol) {
    final p = peers[peerId];
    if (p == null) return;
    p.hostVolume = vol.clamp(0.0, 1.0);
    _sendPeerControl(peerId);
    _broadcastPeers();
    notifyListeners();
  }

  void setPeerMuted(String peerId, bool muted) {
    final p = peers[peerId];
    if (p == null) return;
    p.hostMuted = muted;
    _sendPeerControl(peerId);
    _broadcastPeers();
    notifyListeners();
  }

  void setPeerTrimMs(String peerId, int trimMs) {
    final p = peers[peerId];
    if (p == null) return;
    p.hostTrimMs = trimMs.clamp(-250, 350);
    _recalculateDynamicRoomLatency();
    _sendPeerControl(peerId);
    _broadcastPeers();
    notifyListeners();
  }

  void setPeerStereoMode(String peerId, StereoMode mode) {
    final p = peers[peerId];
    if (p == null) return;
    p.hostStereoMode = mode;
    _sendPeerControl(peerId);
    _broadcastPeers();
    notifyListeners();
  }

  Future<void> kickPeer(String peerId) async {
    if (peerId == hostSelfPeerId) return;
    _reconnectTokens.remove(peerId);
    final ws = _sockets[peerId];
    if (ws != null) {
      await _sendEncryptedJson(ws, {'type': 'KICKED', 'msg': 'Disconnected by the Host.'});
      try {
        await ws.sink.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _removePeer(peerId);
  }

  void _sendPeerControl(String peerId) {
    final p = peers[peerId];
    final ws = _sockets[peerId];
    if (p == null || ws == null) return;
    _sendEncryptedJson(ws, {
      'type': 'PEER_CONTROL',
      'hostVolume': p.hostVolume,
      'hostMuted': p.hostMuted,
      'hostTrimMs': p.hostTrimMs,
      'hostStereoMode': p.hostStereoMode.index,
      'maxRoomLatencyMs': maxRoomLatencyMs,
    });
  }

  String _currentPlaybackStateString() {
    if (isLiveSystemBroadcast) return 'live';
    if (isPlaying) return 'playing';
    if (currentTrackPath == null) return 'stopped';
    return 'paused';
  }

  void _broadcastStateHeartbeat() {
    if (!isRunning || _sockets.isEmpty) return;
    _broadcastEncryptedJson({
      'type': 'STATE_HEARTBEAT',
      'stateSeq': _stateSeq,
      'playbackState': _currentPlaybackStateString(),
      'posMs': currentEstimatedPosMs(),
      'hostTimeMs': _nowMs(),
      'masterVolume': masterVolume,
      'globalMuted': globalMuted,
      'maxRoomLatencyMs': maxRoomLatencyMs,
      'trackVersion': trackVersion,
    });
  }

  String _assignBalancedDownloadUrl(String requestingPeerId) {
    final availableRelays = peers.values
        .where((p) =>
            p.id != requestingPeerId &&
            p.id != hostSelfPeerId &&
            p.canRelay &&
            p.relayUrl != null &&
            p.relayLoad < 8)
        .toList()
      ..sort((a, b) => b.healthScore.compareTo(a.healthScore));

    if (availableRelays.isNotEmpty && peers.length > maxDirectHostDownloads) {
      final chosen = availableRelays.first;
      chosen.relayLoad++;
      return chosen.relayUrl!;
    }
    return _hostDirectAudioUrl();
  }

  Future<void> addTracksToPlaylist(List<PlaylistTrack> tracks) async {
    if (tracks.isEmpty) return;
    final wasEmpty = playlist.isEmpty;
    playlist.addAll(tracks);
    if (wasEmpty || currentTrackIndex < 0) {
      await selectTrackIndex(0, autoPlay: false);
    } else {
      notifyListeners();
    }
  }

  Future<void> selectTrackIndex(int index, {bool autoPlay = true}) async {
    if (index < 0 || index >= playlist.length) return;
    currentTrackIndex = index;
    final track = playlist[index];
    await loadTrack(track.path, track.name);
    if (autoPlay) {
      Future.delayed(const Duration(milliseconds: 420), () {
        broadcastPlay(fromPosMs: 0);
      });
    }
  }

  Future<void> nextTrack({bool autoPlay = true}) async {
    if (playlist.isEmpty) return;
    await selectTrackIndex((currentTrackIndex + 1) % playlist.length, autoPlay: autoPlay);
  }

  Future<void> previousTrack({bool autoPlay = true}) async {
    if (playlist.isEmpty) return;
    await selectTrackIndex(
      (currentTrackIndex - 1 + playlist.length) % playlist.length,
      autoPlay: autoPlay,
    );
  }

  void removeTrackAt(int index) {
    if (index < 0 || index >= playlist.length) return;
    playlist.removeAt(index);
    if (playlist.isEmpty) {
      currentTrackIndex = -1;
      currentTrackPath = null;
      currentTrackName = 'No track selected';
      broadcastStopAll();
    } else if (index < currentTrackIndex) {
      currentTrackIndex--;
    } else if (index == currentTrackIndex) {
      currentTrackIndex = currentTrackIndex.clamp(0, playlist.length - 1);
      selectTrackIndex(currentTrackIndex, autoPlay: isPlaying);
      return;
    }
    notifyListeners();
  }

  Future<void> loadTrack(String path, String name) async {
    lastError = null;
    if (isLiveSystemBroadcast) await stopLiveSystemBroadcast();
    currentTrackPath = path;
    currentTrackName = name;
    _savedTrackNameBeforeLive = name;
    trackVersion++;
    _stateSeq++;
    isPlaying = false;
    lastKnownPosMs = 0;

    for (final p in peers.values) {
      p.relayUrl = null;
      p.relayLoad = 0;
    }

    int index = 0;
    for (final entry in _sockets.entries) {
      final isSelf = entry.key == hostSelfPeerId;
      final delayMs = isSelf
          ? 0
          : (index < maxDirectHostDownloads ? 0 : 1000 + ((index ~/ 8) * 500));
      Future.delayed(Duration(milliseconds: delayMs), () {
        final ws = _sockets[entry.key];
        if (ws == null) return;
        _sendEncryptedJson(ws, {
          'type': 'LOAD_TRACK',
          'trackName': currentTrackName,
          'trackVersion': trackVersion,
          'localPath': isSelf ? currentTrackPath : null,
          'downloadUrl': _assignBalancedDownloadUrl(entry.key),
        });
      });
      if (!isSelf) index++;
    }
    notifyListeners();
  }

  void broadcastPlay({int? fromPosMs}) {
    if (currentTrackPath == null) return;
    _stateSeq++;
    final int startPos = fromPosMs ?? currentEstimatedPosMs();
    final int leadMs = max<int>(900, maxRoomLatencyMs + 500);
    final int startAtHostMs = _nowMs() + leadMs;
    isPlaying = true;
    lastKnownPosMs = startPos;
    lastStateHostTimeMs = startAtHostMs;
    _broadcastEncryptedJson({
      'type': 'PLAY_AT',
      'stateSeq': _stateSeq,
      'posMs': startPos,
      'startAtHostMs': startAtHostMs,
      'maxRoomLatencyMs': maxRoomLatencyMs,
    });
    notifyListeners();
  }

  void broadcastSeek(int targetPosMs) {
    if (currentTrackPath == null) return;
    lastKnownPosMs = targetPosMs < 0 ? 0 : targetPosMs;
    if (isPlaying) {
      broadcastPlay(fromPosMs: lastKnownPosMs);
    } else {
      _stateSeq++;
      _broadcastEncryptedJson({'type': 'SEEK', 'stateSeq': _stateSeq, 'posMs': lastKnownPosMs});
      notifyListeners();
    }
  }

  void broadcastPause() {
    _stateSeq++;
    lastKnownPosMs = currentEstimatedPosMs();
    isPlaying = false;
    _broadcastEncryptedJson({'type': 'PAUSE', 'stateSeq': _stateSeq, 'posMs': lastKnownPosMs});
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  Future<void> broadcastStopAll() async {
    _stateSeq++;
    isPlaying = false;
    lastKnownPosMs = 0;
    if (isLiveSystemBroadcast) await stopLiveSystemBroadcast();
    await _broadcastEncryptedJson({'type': 'STOP_ALL', 'stateSeq': _stateSeq});
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  void _resetLiveClock() {
    _liveStreamAnchorHostMs = 0;
    _liveSamplesSent = 0;
    _lastLiveChunkWallMs = 0;
  }

  Future<bool> startLiveSystemBroadcast() async {
    if (isLiveSystemBroadcast) return true;
    lastError = null;
    broadcastPause();

    final started = await NativeBridge.startSystemAudioCapture();
    if (!started) {
      lastError = Platform.isAndroid
          ? 'Audio capture cancelled or blocked by app DRM. Tap again and choose "Start now" (some protected Android apps disallow playback capture).'
          : 'Could not open Windows audio loopback. Ensure an audio output device is active.';
      AppLogger.warn('AUDIO', lastError!);
      notifyListeners();
      return false;
    }

    _stateSeq++;
    _savedTrackNameBeforeLive = currentTrackPath != null ? currentTrackName : null;
    isLiveSystemBroadcast = true;
    _castPausedForHostMic = false;
    _audioSeq = 0;
    _resetLiveClock();
    currentTrackName = Platform.isWindows
        ? 'LIVE PC AUDIO (Encrypted Stream)'
        : 'LIVE PHONE AUDIO (Encrypted Stream)';

    _broadcastEncryptedJson({
      'type': 'LIVE_BROADCAST_STATE',
      'stateSeq': _stateSeq,
      'active': true,
      'label': currentTrackName,
      'maxRoomLatencyMs': maxRoomLatencyMs,
    });

    await _systemAudioSub?.cancel();
    _systemAudioSub = NativeBridge.systemAudioStream.listen((Uint8List pcmChunk) {
      if (!isLiveSystemBroadcast || _castPausedForHostMic) return;
      if (activeSpeakerId != null) return;
      _sliceAndDistributePcm(
        pcmChunk,
        frameTypeSystemAudio,
        excludePeerId: hostSelfPeerId,
      );
    });

    notifyListeners();
    return true;
  }

  Future<void> stopLiveSystemBroadcast() async {
    _castPausedForHostMic = false;
    await _systemAudioSub?.cancel();
    _systemAudioSub = null;
    await NativeBridge.stopSystemAudioCapture();
    if (isLiveSystemBroadcast) {
      _stateSeq++;
      isLiveSystemBroadcast = false;
      _resetLiveClock();
      currentTrackName = _savedTrackNameBeforeLive ?? 'No track selected';
      _broadcastEncryptedJson({
        'type': 'LIVE_BROADCAST_STATE',
        'stateSeq': _stateSeq,
        'active': false,
        'label': currentTrackName,
      });
      _broadcastStateHeartbeat();
    }
    notifyListeners();
  }

  Future<void> _resumeCastIfPausedForHostMic() async {
    if (!_castPausedForHostMic) return;
    _castPausedForHostMic = false;
    if (isLiveSystemBroadcast && Platform.isAndroid) {
      final resumed = await NativeBridge.startSystemAudioCapture();
      if (!resumed) {
        await stopLiveSystemBroadcast();
      } else {
        _resetLiveClock();
      }
    }
  }

  void _sliceAndDistributePcm(
    Uint8List rawPcm,
    int frameType, {
    String? excludePeerId,
  }) {
    final key = _roomAudioKey;
    if (key == null || !isRunning) return;
    if (_queuedAudioEncrypts >= 6) return;

    final int now = _nowMs();
    final int dynamicLeadMs = max<int>(70, maxRoomLatencyMs + 45);

    if (_liveStreamAnchorHostMs == 0 || (now - _lastLiveChunkWallMs) > 250) {
      _liveStreamAnchorHostMs = now + dynamicLeadMs;
      _liveSamplesSent = 0;
    }
    _lastLiveChunkWallMs = now;

    for (int offset = 0; offset < rawPcm.length; offset += maxPcmPayloadBytes) {
      int end = offset + maxPcmPayloadBytes;
      if (end > rawPcm.length) end = rawPcm.length;
      if ((end - offset).isOdd) end--;
      if (end <= offset) break;

      final payloadLen = end - offset;
      final samplesInSlice = payloadLen ~/ 2;
      int playAtHostMs = _liveStreamAnchorHostMs + ((_liveSamplesSent * 1000) ~/ 44100);

      if (playAtHostMs < now + 25 || playAtHostMs > now + dynamicLeadMs + 180) {
        _liveStreamAnchorHostMs = now + dynamicLeadMs;
        _liveSamplesSent = 0;
        playAtHostMs = _liveStreamAnchorHostMs;
      }
      _liveSamplesSent += samplesInSlice;

      final seq = _audioSeq++;
      final plainFrame = Uint8List(plainAudioHeaderBytes + payloadLen);
      plainFrame[0] = frameType;
      final headerView = ByteData.sublistView(plainFrame, 0, plainAudioHeaderBytes);
      headerView.setUint32(1, seq, Endian.big);
      headerView.setInt64(5, playAtHostMs, Endian.big);
      plainFrame.setRange(plainAudioHeaderBytes, plainFrame.length, rawPcm, offset);

      _queuedAudioEncrypts++;
      _audioEncryptChain = _audioEncryptChain.then((_) async {
        try {
          if (!isRunning) return;
          final encryptedPacket = await ChorusSecurity.encryptAudioPacket(
            plainFrame: plainFrame,
            sessionKey: key,
            roomRoutingTag: _roomRoutingTag,
          );
          encryptedPacketsSent++;
          _distributeEncryptedAudioPacket(encryptedPacket, excludePeerId: excludePeerId);
        } catch (_) {
        } finally {
          _queuedAudioEncrypts = max<int>(0, _queuedAudioEncrypts - 1);
        }
      });
    }
  }

  void _distributeEncryptedAudioPacket(Uint8List encryptedPacket, {String? excludePeerId}) {
    if (_udpSocket != null && peers.length > 12) {
      _sendUdpBroadcast(encryptedPacket, liveAudioUdpPort);
      return;
    }
    for (final entry in _sockets.entries) {
      if (entry.key != excludePeerId) {
        try {
          entry.value.sink.add(encryptedPacket);
        } catch (_) {}
      }
    }
  }

  Future<void> setMicPermission(String peerId, bool allow) async {
    final prevSpeaker = activeSpeakerId;
    for (final p in peers.values) {
      p.micAllowed = false;
    }

    if (prevSpeaker != null && prevSpeaker != peerId) {
      final prevWs = _sockets[prevSpeaker];
      if (prevWs != null) {
        await _sendEncryptedJson(prevWs, {'type': 'MIC_GRANTED', 'allowed': false});
      }
    }

    if (allow && peers.containsKey(peerId)) {
      if (peerId == hostSelfPeerId && isLiveSystemBroadcast && Platform.isAndroid) {
        _castPausedForHostMic = true;
        await NativeBridge.stopSystemAudioCapture();
        await Future.delayed(const Duration(milliseconds: 120));
      }

      _resetLiveClock();
      peers[peerId]!.micAllowed = true;
      peers[peerId]!.micRequested = false;
      activeSpeakerId = peerId;
      final ws = _sockets[peerId];
      if (ws != null) {
        await _sendEncryptedJson(ws, {'type': 'MIC_GRANTED', 'allowed': true});
      }
      await _broadcastEncryptedJson({
        'type': 'VOICE_STATE',
        'speaking': true,
        'speakerName': peers[peerId]!.name,
      });
      _pushHostNotification('${peers[peerId]!.name} is now LIVE on microphone');
    } else {
      if (peers.containsKey(peerId)) {
        peers[peerId]!.micRequested = false;
        final ws = _sockets[peerId];
        if (ws != null) {
          await _sendEncryptedJson(ws, {'type': 'MIC_GRANTED', 'allowed': false});
        }
      }
      if (activeSpeakerId == peerId || !allow) {
        final wasHost = activeSpeakerId == hostSelfPeerId;
        activeSpeakerId = null;
        _resetLiveClock();
        await _broadcastEncryptedJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
        if (wasHost) await _resumeCastIfPausedForHostMic();
      }
    }
    _broadcastPeers();
    notifyListeners();
  }

  void _sendDiscoveryBeacon() {
    if (_udpSocket == null || !isRunning || !hasValidLanIp) return;
    final beacon = utf8.encode(jsonEncode({
      'app': 'ChorusHere',
      'v': 2,
      'hostId': hostInstanceId,
      'roomId': roomId,
      'host': roomName,
      'ip': localIp,
      'port': wsHttpPort,
      'peers': peers.length,
      'maxPeers': maxPeers,
      'requireApproval': requireHostApprovalForPin,
    }));
    _sendUdpBroadcast(Uint8List.fromList(beacon), discoveryUdpPort);
  }

  void _sendUdpBroadcast(Uint8List bytes, int port) {
    if (_udpSocket == null) return;
    try {
      _udpSocket!.send(bytes, InternetAddress('255.255.255.255'), port);
      for (final ip in detectedLanIps) {
        final parts = ip.split('.');
        if (parts.length == 4) {
          _udpSocket!.send(
            bytes,
            InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'),
            port,
          );
        }
      }
    } catch (_) {}
  }

  void _removePeer(String? peerId) {
    if (peerId == null) return;
    final removedName = peers[peerId]?.name;
    final ws = _sockets.remove(peerId);
    if (ws != null) _admittedSocketToPeerId.remove(ws);
    peers.remove(peerId);
    _peerReplayGuards.remove(peerId);
    _peerLastSeenMs.remove(peerId);
    _peerRttMs.remove(peerId);
    if (activeSpeakerId == peerId) {
      activeSpeakerId = null;
      _resetLiveClock();
      _broadcastEncryptedJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
    }
    _recalculateDynamicRoomLatency(
      triggerReason: removedName != null ? '$removedName left' : null,
    );
    _broadcastPeers();
    notifyListeners();
  }

  void _broadcastPeers() {
    _broadcastEncryptedJson({
      'type': 'PEERS',
      'list': peers.values.map((e) => e.toJson()).toList(),
    });
  }

  Future<void> _sendEncryptedJson(WebSocketChannel ws, JsonMap payload) async {
    final key = _roomAudioKey;
    if (key == null) return;
    try {
      final cipherJson = await ChorusSecurity.encryptControlMessage(payload, key, roomId);
      encryptedPacketsSent++;
      ws.sink.add(cipherJson);
    } catch (e) {
      AppLogger.warn('SEC', 'Failed sending encrypted control frame: $e');
    }
  }

  Future<void> _broadcastEncryptedJson(JsonMap payload) async {
    final key = _roomAudioKey;
    if (key == null || _sockets.isEmpty) return;
    try {
      final cipherJson = await ChorusSecurity.encryptControlMessage(payload, key, roomId);
      encryptedPacketsSent++;
      for (final ws in _sockets.values) {
        try {
          ws.sink.add(cipherJson);
        } catch (_) {}
      }
    } catch (e) {
      AppLogger.warn('SEC', 'Broadcast encrypt error: $e');
    }
  }

  int currentEstimatedPosMs() {
    if (!isPlaying) return lastKnownPosMs;
    final elapsed = _nowMs() - lastStateHostTimeMs;
    return lastKnownPosMs + (elapsed > 0 ? elapsed : 0);
  }

  String _hostDirectAudioUrl() =>
      'http://$localIp:$wsHttpPort/audio?token=$_httpAuthToken&v=$trackVersion';
  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  Future<void> stopRoom() async {
    if (!isRunning) return;
    AppLogger.info('HOST', 'Shutting down room "$roomName" cleanly');
    _beaconTimer?.cancel();
    _heartbeatTimer?.cancel();
    _notifClearTimer?.cancel();

    for (final rec in _pendingApprovals.values) {
      rec.timeoutTimer.cancel();
      try {
        rec.ws.sink.add(jsonEncode({'type': 'ERROR', 'msg': 'Host closed the room.'}));
        rec.ws.sink.close();
      } catch (_) {}
    }
    _pendingApprovals.clear();

    await broadcastStopAll();
    await _broadcastEncryptedJson({
      'type': 'HOST_SHUTTING_DOWN',
      'msg': 'Host ended the session.',
    });
    await Future.delayed(const Duration(milliseconds: 120));

    for (final ws in _sockets.values) {
      try {
        await ws.sink.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    _sockets.clear();
    _admittedSocketToPeerId.clear();
    _peerReplayGuards.clear();
    peers.clear();
    _peerLastSeenMs.clear();
    _peerRttMs.clear();
    _reconnectTokens.clear();
    _udpSocket?.close();
    _udpSocket = null;
    try {
      await _server?.close(force: true).timeout(const Duration(seconds: 2));
    } catch (_) {}
    await NativeBridge.stopLocalHotspot();
    hotspotSsid = null;
    hotspotPass = null;
    isRunning = false;
    isPlaying = false;
    hostSelfPeerId = null;
    activeSpeakerId = null;
    _roomAudioKey = null;
    notifyListeners();
  }
}

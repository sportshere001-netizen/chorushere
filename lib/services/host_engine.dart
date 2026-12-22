import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/chorus_models.dart';
import 'native_bridge.dart';

class HostEngine extends ChangeNotifier {
  static const int wsHttpPort = 8765;
  static const int discoveryUdpPort = 8766;
  static const int liveAudioUdpPort = 8767;
  static const int maxDirectHostDownloads = 6;
  static const int frameTypeSystemAudio = 1;
  static const int frameTypeMicVoice = 2;
  static const int audioHeaderBytes = 20;
  static const int maxPcmPayloadBytes = 880;

  final String hostInstanceId = const Uuid().v4();

  HttpServer? _server;
  RawDatagramSocket? _udpSocket;
  StreamSubscription<Uint8List>? _systemAudioSub;

  String roomName = 'Living Room';
  String localIp = '';
  List<String> detectedLanIps = [];
  String sessionPin = '';
  String? hostSelfPeerId;

  String? hotspotSsid;
  String? hotspotPass;
  bool get hasOfflineHotspot => hotspotSsid != null && hotspotSsid!.isNotEmpty;

  // Authoritative Host Master Audio Controls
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

  void _pushHostNotification(String message) {
    latestNotification = message;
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
    final creds = await NativeBridge.startLocalHotspot();
    if (creds == null || (creds['ssid'] ?? '').isEmpty) {
      lastError =
          'Could not create in-app hotspot. Turn off manual Hotspot first or allow Location / Nearby Wi-Fi permissions.';
      notifyListeners();
      return false;
    }
    hotspotSsid = creds['ssid'];
    hotspotPass = creds['pass'];
    await Future.delayed(const Duration(milliseconds: 900));
    final ok = await startRoom(name);
    if (ok) {
      _pushHostNotification(
        'Offline Hotspot "${hotspotSsid!}" ready — guests can auto-join via QR!',
      );
    }
    return ok;
  }

  Future<bool> startRoom(String name) async {
    if (isRunning) return true;
    lastError = null;
    try {
      await NativeBridge.bindWifiNetwork();
      roomName = name.trim().isEmpty ? 'ChorusHere Room' : name.trim();
      sessionPin = const Uuid().v4().substring(0, 4).toUpperCase();
      await refreshLanIps();

      if (!hasValidLanIp) {
        lastError =
            'No Wi-Fi or Hotspot IP found. Tap "Create 1-Tap Offline Hotspot" or connect devices to the same Wi-Fi, then try again.';
        notifyListeners();
        return false;
      }

      final wsHandler = webSocketHandler((WebSocketChannel ws, String? protocol) {
        String? peerId;

        ws.stream.listen(
          (message) {
            if (message is List<int>) {
              if (peerId != null && activeSpeakerId == peerId) {
                _sliceAndDistributePcm(
                  Uint8List.fromList(message),
                  frameTypeMicVoice,
                  excludePeerId: peerId,
                );
              }
              return;
            }

            if (message is String) {
              final data = jsonDecode(message) as Map<String, dynamic>;
              _handleClientMessage(ws, data, (id) => peerId = id, peerId);
            }
          },
          onDone: () => _removePeer(peerId),
          onError: (_) => _removePeer(peerId),
        );
      });

      final handler = Cascade().add(_httpAudioHandler).add(wsHandler).handler;
      _server = await shelf_io.serve(handler, InternetAddress.anyIPv4, wsHttpPort);

      try {
        _udpSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        _udpSocket!.broadcastEnabled = true;
      } catch (_) {}

      isRunning = true;

      _beaconTimer = Timer.periodic(const Duration(milliseconds: 1400), (_) {
        _sendDiscoveryBeacon();
      });
      _sendDiscoveryBeacon();

      _heartbeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _broadcastStateHeartbeat();
      });

      notifyListeners();
      return true;
    } catch (e) {
      lastError = 'Could not start room (port $wsHttpPort may be busy): $e';
      notifyListeners();
      return false;
    }
  }

  Future<void> refreshLanIps() async {
    final scored = <(int, String)>[];
    final seen = <String>{};

    try {
      final wifiIp = await NetworkInfo().getWifiIP();
      if (_isValidPrivateLanIp(wifiIp)) {
        seen.add(wifiIp!);
        scored.add((100, wifiIp));
      }
    } catch (_) {}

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
          if (!_isValidPrivateLanIp(ip) || seen.contains(ip)) continue;
          seen.add(ip);

          int score = 50;
          if (isVirtual) score -= 40;
          if (lowerName.contains('wi-fi') ||
              lowerName.contains('wifi') ||
              lowerName.contains('wlan') ||
              lowerName.contains('swlan') ||
              lowerName.contains('ap')) {
            score += 40;
          }
          if (ip.startsWith('192.168.')) score += 20;
          scored.add((score, ip));
        }
      }
    } catch (_) {}

    scored.sort((a, b) => b.$1.compareTo(a.$1));
    detectedLanIps = scored.map((e) => e.$2).toList();
    localIp = detectedLanIps.isNotEmpty ? detectedLanIps.first : '';
    notifyListeners();
  }

  bool _isValidPrivateLanIp(String? ip) {
    if (ip == null || ip.isEmpty) return false;
    if (ip == '127.0.0.1' || ip == '0.0.0.0' || ip.startsWith('169.254.')) {
      return false;
    }
    return ip.startsWith('192.168.') ||
        ip.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[0-1])\.').hasMatch(ip);
  }

  void _recalculateDynamicRoomLatency({String? triggerReason}) {
    int maxLat = 20;
    for (final p in peers.values) {
      if (p.totalLatencyMs > maxLat) {
        maxLat = p.totalLatencyMs;
      }
    }
    final changed = maxLat != maxRoomLatencyMs;
    maxRoomLatencyMs = maxLat.clamp(20, 450);

    if (triggerReason != null) {
      _pushHostNotification('$triggerReason • Auto-Sync Target: ${maxRoomLatencyMs}ms');
    }

    if (changed || triggerReason != null) {
      _broadcastStateHeartbeat();
    }
  }

  void _handleClientMessage(
    WebSocketChannel ws,
    Map<String, dynamic> data,
    void Function(String) setPeerId,
    String? currentPeerId,
  ) {
    final type = data['type'];

    if (type == 'AUTH') {
      if ((data['pin'] ?? '').toString().trim().toUpperCase() != sessionPin) {
        ws.sink.add(jsonEncode({
          'type': 'ERROR',
          'msg': 'Incorrect Room PIN (Host PIN is $sessionPin)',
        }));
        ws.sink.close();
        return;
      }
      final id = data['id'] as String;
      setPeerId(id);
      _sockets[id] = ws;

      final outName = (data['outputName'] ?? 'Built-in Speaker').toString();
      final outType = (data['outputType'] ?? 'builtin').toString();
      final hwLatency = (data['hardwareLatencyMs'] as num?)?.toInt() ?? 20;

      peers[id] = ConnectedPeer(
        id: id,
        name: data['name'] ?? 'Speaker',
        platform: data['platform'] ?? 'DEVICE',
        batteryLevel: data['batteryLevel'] ?? 100,
        isCharging: data['isCharging'] ?? false,
        canRelay: data['canRelay'] ?? false,
        outputName: outName,
        outputType: outType,
        hardwareLatencyMs: hwLatency,
      );

      _recalculateDynamicRoomLatency(
        triggerReason: id == hostSelfPeerId
            ? null
            : '${peers[id]!.name} connected ($outName)',
      );

      ws.sink.add(jsonEncode({
        'type': 'AUTH_OK',
        'roomName': roomName,
        'pin': sessionPin,
        'trackName': currentTrackName,
        'trackVersion': trackVersion,
        'localPath': id == hostSelfPeerId ? currentTrackPath : null,
        'downloadUrl': currentTrackPath != null ? _assignBalancedDownloadUrl(id) : null,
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
    } else if (type == 'PING') {
      ws.sink.add(jsonEncode({
        'type': 'PONG',
        'clientSendMs': data['clientSendMs'],
        'hostTimeMs': _nowMs(),
      }));
    } else if (type == 'OUTPUT_CHANGED' && currentPeerId != null) {
      final p = peers[currentPeerId];
      if (p != null) {
        final newName = (data['outputName'] ?? 'Speaker').toString();
        final newType = (data['outputType'] ?? 'builtin').toString();
        final newLat = (data['hardwareLatencyMs'] as num?)?.toInt() ?? 20;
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
    } else if (type == 'HEALTH_UPDATE' && currentPeerId != null) {
      final p = peers[currentPeerId];
      if (p != null) {
        p.batteryLevel = data['batteryLevel'] ?? p.batteryLevel;
        p.isCharging = data['isCharging'] ?? p.isCharging;
        p.canRelay = data['canRelay'] ?? p.canRelay;
        notifyListeners();
      }
    } else if (type == 'RELAY_READY' && currentPeerId != null) {
      final p = peers[currentPeerId];
      if (p != null) {
        p.relayUrl = data['relayUrl'] as String?;
        notifyListeners();
      }
    } else if (type == 'MIC_REQUEST' && currentPeerId != null) {
      peers[currentPeerId]?.micRequested = true;
      _pushHostNotification(
        '${peers[currentPeerId]?.name ?? "A guest"} is asking to use the mic',
      );
      _broadcastPeers();
      notifyListeners();
    } else if (type == 'MIC_STOP' && currentPeerId != null) {
      if (activeSpeakerId == currentPeerId) {
        activeSpeakerId = null;
        _broadcastJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
      }
      peers[currentPeerId]?.micRequested = false;
      peers[currentPeerId]?.micAllowed = false;
      _broadcastPeers();
      notifyListeners();
    }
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

  void kickPeer(String peerId) {
    if (peerId == hostSelfPeerId) return;
    _sockets[peerId]?.sink.add(jsonEncode({
      'type': 'KICKED',
      'msg': 'Disconnected by the Host.',
    }));
    _sockets[peerId]?.sink.close();
    _removePeer(peerId);
  }

  void _sendPeerControl(String peerId) {
    final p = peers[peerId];
    if (p == null) return;
    _sockets[peerId]?.sink.add(jsonEncode({
      'type': 'PEER_CONTROL',
      'hostVolume': p.hostVolume,
      'hostMuted': p.hostMuted,
      'hostTrimMs': p.hostTrimMs,
      'hostStereoMode': p.hostStereoMode.index,
      'maxRoomLatencyMs': maxRoomLatencyMs,
    }));
  }

  String _currentPlaybackStateString() {
    if (isLiveSystemBroadcast) return 'live';
    if (isPlaying) return 'playing';
    if (currentTrackPath == null) return 'stopped';
    return 'paused';
  }

  void _broadcastStateHeartbeat() {
    if (!isRunning) return;
    _broadcastJson({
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

  Future<Response> _httpAudioHandler(Request request) async {
    if (request.url.path != 'audio') return Response.notFound('Not found');
    if (request.url.queryParameters['pin'] != sessionPin || currentTrackPath == null) {
      return Response.forbidden('Unauthorized');
    }
    final file = File(currentTrackPath!);
    if (!await file.exists()) return Response.notFound('File missing');
    final totalLength = await file.length();
    final rangeHeader = request.headers['range'];

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final parts = rangeHeader.substring(6).split('-');
      final start = int.tryParse(parts[0]) ?? 0;
      final end = (parts.length > 1 && parts[1].isNotEmpty)
          ? int.parse(parts[1])
          : totalLength - 1;
      final clampedEnd = end >= totalLength ? totalLength - 1 : end;
      return Response(
        206,
        body: file.openRead(start, clampedEnd + 1),
        headers: {
          'Content-Type': 'audio/mpeg',
          'Accept-Ranges': 'bytes',
          'Content-Range': 'bytes $start-$clampedEnd/$totalLength',
          'Content-Length': '${clampedEnd - start + 1}',
        },
      );
    }

    return Response.ok(
      file.openRead(),
      headers: {
        'Content-Type': 'audio/mpeg',
        'Accept-Ranges': 'bytes',
        'Content-Length': '$totalLength',
      },
    );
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
        if (!_sockets.containsKey(entry.key)) return;
        entry.value.sink.add(jsonEncode({
          'type': 'LOAD_TRACK',
          'trackName': currentTrackName,
          'trackVersion': trackVersion,
          'localPath': isSelf ? currentTrackPath : null,
          'downloadUrl': _assignBalancedDownloadUrl(entry.key),
        }));
      });
      if (!isSelf) index++;
    }
    notifyListeners();
  }

  void broadcastPlay({int? fromPosMs}) {
    if (currentTrackPath == null) return;
    _stateSeq++;
    final int startPos = fromPosMs ?? currentEstimatedPosMs();
    final int leadMs = max<int>(900, maxRoomLatencyMs + 550);
    final int startAtHostMs = _nowMs() + leadMs;
    isPlaying = true;
    lastKnownPosMs = startPos;
    lastStateHostTimeMs = startAtHostMs;
    _broadcastJson({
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
      _broadcastJson({'type': 'SEEK', 'stateSeq': _stateSeq, 'posMs': lastKnownPosMs});
      notifyListeners();
    }
  }

  void broadcastPause() {
    _stateSeq++;
    lastKnownPosMs = currentEstimatedPosMs();
    isPlaying = false;
    _broadcastJson({'type': 'PAUSE', 'stateSeq': _stateSeq, 'posMs': lastKnownPosMs});
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  Future<void> broadcastStopAll() async {
    _stateSeq++;
    isPlaying = false;
    lastKnownPosMs = 0;
    if (isLiveSystemBroadcast) {
      await stopLiveSystemBroadcast();
    }
    _broadcastJson({'type': 'STOP_ALL', 'stateSeq': _stateSeq});
    _broadcastStateHeartbeat();
    notifyListeners();
  }

  Future<bool> startLiveSystemBroadcast() async {
    if (isLiveSystemBroadcast) return true;
    lastError = null;
    broadcastPause();

    final started = await NativeBridge.startSystemAudioCapture();
    if (!started) {
      lastError = Platform.isAndroid
          ? 'Audio capture was cancelled. Tap again and choose "Start now" to share YouTube/app audio.'
          : 'Could not open Windows audio loopback. Ensure an audio output speaker is active.';
      notifyListeners();
      return false;
    }

    _stateSeq++;
    _savedTrackNameBeforeLive = currentTrackPath != null ? currentTrackName : null;
    isLiveSystemBroadcast = true;
    _audioSeq = 0;
    currentTrackName = Platform.isWindows
        ? 'LIVE PC AUDIO (YouTube, Spotify, Any App)'
        : 'LIVE PHONE AUDIO (YouTube, Browser, Apps)';

    _broadcastJson({
      'type': 'LIVE_BROADCAST_STATE',
      'stateSeq': _stateSeq,
      'active': true,
      'label': currentTrackName,
      'maxRoomLatencyMs': maxRoomLatencyMs,
    });

    await _systemAudioSub?.cancel();
    _systemAudioSub = NativeBridge.systemAudioStream.listen((Uint8List pcmChunk) {
      if (!isLiveSystemBroadcast) return;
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
    await _systemAudioSub?.cancel();
    _systemAudioSub = null;
    await NativeBridge.stopSystemAudioCapture();
    if (isLiveSystemBroadcast) {
      _stateSeq++;
      isLiveSystemBroadcast = false;
      currentTrackName = _savedTrackNameBeforeLive ?? 'No track selected';
      _broadcastJson({
        'type': 'LIVE_BROADCAST_STATE',
        'stateSeq': _stateSeq,
        'active': false,
        'label': currentTrackName,
      });
      _broadcastStateHeartbeat();
    }
    notifyListeners();
  }

  void _sliceAndDistributePcm(
    Uint8List rawPcm,
    int frameType, {
    String? excludePeerId,
  }) {
    final pinBytes = utf8.encode(sessionPin.padRight(4).substring(0, 4));
    final int targetLeadMs = max<int>(80, maxRoomLatencyMs + 50);
    final int playAtHostMs = _nowMs() + targetLeadMs;

    for (int offset = 0; offset < rawPcm.length; offset += maxPcmPayloadBytes) {
      int end = offset + maxPcmPayloadBytes;
      if (end > rawPcm.length) end = rawPcm.length;
      if ((end - offset).isOdd) end--;
      if (end <= offset) break;

      final payloadLen = end - offset;
      final packet = Uint8List(audioHeaderBytes + payloadLen);
      packet.setRange(0, 4, pinBytes);
      packet[4] = frameType;
      final headerView = ByteData.sublistView(packet, 0, audioHeaderBytes);
      headerView.setUint32(5, _audioSeq++, Endian.big);
      headerView.setInt64(9, playAtHostMs, Endian.big);
      packet.setRange(audioHeaderBytes, packet.length, rawPcm, offset);

      _distributeLiveAudioFrame(packet, excludePeerId: excludePeerId);
    }
  }

  void _distributeLiveAudioFrame(Uint8List framedPacket, {String? excludePeerId}) {
    if (_udpSocket != null && peers.length > 12) {
      _sendUdpBroadcast(framedPacket, liveAudioUdpPort);
      return;
    }

    for (final entry in _sockets.entries) {
      if (entry.key != excludePeerId) {
        try {
          entry.value.sink.add(framedPacket);
        } catch (_) {}
      }
    }
  }

  void setMicPermission(String peerId, bool allow) {
    for (final p in peers.values) {
      p.micAllowed = false;
    }
    if (allow && peers.containsKey(peerId)) {
      peers[peerId]!.micAllowed = true;
      peers[peerId]!.micRequested = false;
      activeSpeakerId = peerId;
      _sockets[peerId]?.sink.add(jsonEncode({'type': 'MIC_GRANTED', 'allowed': true}));
      _broadcastJson({
        'type': 'VOICE_STATE',
        'speaking': true,
        'speakerName': peers[peerId]!.name,
      });
    } else {
      if (activeSpeakerId != null) {
        _sockets[activeSpeakerId]?.sink.add(jsonEncode({'type': 'MIC_GRANTED', 'allowed': false}));
      }
      activeSpeakerId = null;
      _broadcastJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
    }
    _broadcastPeers();
    notifyListeners();
  }

  void _sendDiscoveryBeacon() {
    if (_udpSocket == null || !isRunning || !hasValidLanIp) return;
    final beacon = utf8.encode(jsonEncode({
      'app': 'ChorusHere',
      'hostId': hostInstanceId,
      'host': roomName,
      'ip': localIp,
      'port': wsHttpPort,
      'pin': sessionPin,
      'peers': peers.length,
      if (hotspotSsid != null) 'ssid': hotspotSsid,
      if (hotspotPass != null) 'pass': hotspotPass,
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
    _sockets.remove(peerId);
    peers.remove(peerId);
    if (activeSpeakerId == peerId) {
      activeSpeakerId = null;
      _broadcastJson({'type': 'VOICE_STATE', 'speaking': false, 'speakerName': ''});
    }
    _recalculateDynamicRoomLatency(
      triggerReason: removedName != null ? '$removedName left' : null,
    );
    _broadcastPeers();
    notifyListeners();
  }

  void _broadcastPeers() {
    _broadcastJson({
      'type': 'PEERS',
      'list': peers.values.map((e) => e.toJson()).toList(),
    });
  }

  void _broadcastJson(Map<String, dynamic> map) {
    final encoded = jsonEncode(map);
    for (final ws in _sockets.values) {
      try {
        ws.sink.add(encoded);
      } catch (_) {}
    }
  }

  int currentEstimatedPosMs() {
    if (!isPlaying) return lastKnownPosMs;
    final elapsed = _nowMs() - lastStateHostTimeMs;
    return lastKnownPosMs + (elapsed > 0 ? elapsed : 0);
  }

  String _hostDirectAudioUrl() =>
      'http://$localIp:$wsHttpPort/audio?pin=$sessionPin&v=$trackVersion';
  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  Future<void> stopRoom() async {
    _beaconTimer?.cancel();
    _heartbeatTimer?.cancel();
    _notifClearTimer?.cancel();
    await broadcastStopAll();
    for (final ws in _sockets.values) {
      await ws.sink.close();
    }
    _sockets.clear();
    peers.clear();
    _udpSocket?.close();
    _udpSocket = null;
    await _server?.close(force: true);
    await NativeBridge.stopLocalHotspot();
    hotspotSsid = null;
    hotspotPass = null;
    isRunning = false;
    isPlaying = false;
    hostSelfPeerId = null;
    notifyListeners();
  }
}

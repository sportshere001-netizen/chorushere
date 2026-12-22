import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:mp_audio_stream/mp_audio_stream.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../models/chorus_models.dart';
import 'host_engine.dart';
import 'native_bridge.dart';
import 'preferences_service.dart';

class _TimedAudioFrame {
  final int playAtLocalMs;
  final Uint8List pcm;
  _TimedAudioFrame(this.playAtLocalMs, this.pcm);
}

class ClientEngine extends ChangeNotifier {
  final PreferencesService prefs;
  final String ignoreHostInstanceId;
  final String deviceId = const Uuid().v4();
  final Player player = Player();
  final AudioRecorder _micRecorder = AudioRecorder();
  final AudioStream _liveAudioOut = getAudioStream();
  final Battery _battery = Battery();

  bool _isLiveAudioOutInitialized = false;

  WebSocketChannel? _channel;
  RawDatagramSocket? _discoveryListener;
  RawDatagramSocket? _liveAudioUdpListener;
  HttpServer? _localRelayServer;
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<AudioDevice>? _audioDeviceSub;
  StreamSubscription<NativeAudioOutputInfo>? _nativeOutputSub;
  Timer? _scheduledPlayTimer;
  Timer? _clockPingTimer;
  Timer? _healthTimer;
  Timer? _livePlayTimer;

  final SplayTreeMap<int, _TimedAudioFrame> _liveQueue = SplayTreeMap();

  VoidCallback? onHostTrackFinished;

  bool isConnected = false;
  bool isLocalHostDevice = false;
  bool isPlaying = false;
  bool isLiveBroadcastReceiving = false;
  bool isCachingTrack = false;
  String connectedRoomName = '';
  String connectedPin = '';
  String? lastError;
  String? _cachedTrackFilePath;
  int _cachedTrackVersion = -1;
  Map<String, dynamic>? _pendingPlayAt;

  // Host Remote Volume & Sync Control
  bool syncHardwareVolume = true;
  double _lastSyncedHwVol = -1.0;
  double hostMasterVolume = 0.72;
  bool hostGlobalMuted = false;
  double hostPeerVolume = 1.0;
  bool hostPeerMuted = false;
  int hostTrimMs = 0;
  int roomMaxLatencyMs = 20;

  // Automatic Old/New Device Pipeline Warmup Self-Calibration
  int _learnedWarmupBiasMs = 0;

  // Lowest-RTT Cristian Clock Sync
  int clockOffsetMs = 0;
  int lastRttMs = 0;
  int _bestRttMs = 9999;

  Duration trackPosition = Duration.zero;
  Duration trackDuration = Duration.zero;

  int batteryLevel = 100;
  bool isCharging = false;
  bool isEcoModeActive = false;
  bool isServingAsRelay = false;

  double userVolume = 1.0; // Kept at 1.0 by default so Host Master Volume aligns all speakers equally!
  final MixerSettings mixer = MixerSettings();
  String currentTrackName = 'Ready to connect';
  String? activeSpeakerName;
  bool isSomeoneSpeaking = false;
  bool micRequested = false;
  bool micGranted = false;
  List<ConnectedPeer> peers = [];
  final Map<String, DiscoveredRoom> nearbyRooms = {};

  bool get hasCachedTrack => _cachedTrackFilePath != null;
  int get effectiveLatencyOffsetMs =>
      mixer.btOffsetMs + hostTrimMs + _learnedWarmupBiasMs;

  ClientEngine(this.prefs, {required this.ignoreHostInstanceId}) {
    prefs.addListener(_onPrefsChanged);
    _applyEffectiveVolume(pushHardware: false);
    _startDiscoveryListener();
    _startHealthMonitor();
    _initAudioOutputMonitoring();

    _posSub = player.stream.position.listen((pos) {
      if ((pos.inMilliseconds - trackPosition.inMilliseconds).abs() >= 350) {
        trackPosition = pos;
        notifyListeners();
      }
    });
    _durSub = player.stream.duration.listen((dur) {
      trackDuration = dur;
      notifyListeners();
    });
    _completedSub = player.stream.completed.listen((done) {
      if (done && isPlaying) {
        isPlaying = false;
        notifyListeners();
        if (isLocalHostDevice) {
          onHostTrackFinished?.call();
        }
      }
    });
  }

  /// Lazily opens live PCM output ONLY when Live Broadcast or Intercom is active (saves battery/RAM!)
  void _ensureLiveAudioOutReady() {
    if (_isLiveAudioOutInitialized) return;
    _liveAudioOut.init(
      sampleRate: 44100,
      channels: 1,
      bufferMilliSec: 260,
      waitingBufferMilliSec: 25,
    );
    _liveAudioOut.resume();
    _isLiveAudioOutInitialized = true;
  }

  void _releaseLiveAudioOut() {
    if (!_isLiveAudioOutInitialized) return;
    try {
      _liveAudioOut.uninit();
    } catch (_) {}
    _isLiveAudioOutInitialized = false;
  }

  Future<void> _initAudioOutputMonitoring() async {
    if (Platform.isAndroid) {
      final current = await NativeBridge.getCurrentAudioOutput();
      if (current != null) _applyNativeOutputInfo(current);
      _nativeOutputSub = NativeBridge.audioOutputStream.listen(_applyNativeOutputInfo);
    } else {
      _autoCalibrateDesktopDevice(player.state.audioDevice);
      _audioDeviceSub = player.stream.audioDevice.listen(_autoCalibrateDesktopDevice);
    }
  }

  void _applyNativeOutputInfo(NativeAudioOutputInfo info) {
    mixer.outputName = info.name;
    mixer.outputType = info.type;
    mixer.detectedOutputLabel = '${info.name} (Auto +${info.latencyMs} ms)';
    if (mixer.autoSyncEnabled) {
      mixer.btOffsetMs = info.latencyMs;
    }
    _learnedWarmupBiasMs = 0;
    _reportAudioOutputToHost();
    notifyListeners();
  }

  void _autoCalibrateDesktopDevice(AudioDevice device) {
    final descriptor = '${device.name} ${device.description}'.toLowerCase();
    final cleanName = device.description.isNotEmpty ? device.description : 'PC Speaker';

    const theaterBtKeywords = ['soundbar', 'bar', 'theater', 'theatre', 'home', 'avr', 'jbl', 'boat', 'sony', 'bose', 'lg', 'samsung'];
    const btKeywords = ['bluetooth', 'a2dp', 'buds', 'airpods', 'headset', 'earbuds', 'wireless', 'tws', 'hands-free'];
    const hdmiKeywords = ['hdmi', 'spdif', 'optical', 'displayport', 'tv', 'digital audio'];

    final bool isBt = btKeywords.any((k) => descriptor.contains(k));
    final bool isTheaterName = theaterBtKeywords.any((k) => descriptor.contains(k));

    if (isBt && isTheaterName) {
      mixer.outputName = cleanName;
      mixer.outputType = 'bluetooth';
      mixer.detectedOutputLabel = '$cleanName (BT Home Theater Auto +260 ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = 260;
    } else if (isBt) {
      mixer.outputName = cleanName;
      mixer.outputType = 'bluetooth';
      mixer.detectedOutputLabel = '$cleanName (BT Auto +190 ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = 190;
    } else if (hdmiKeywords.any((k) => descriptor.contains(k))) {
      mixer.outputName = cleanName;
      mixer.outputType = 'theater';
      mixer.detectedOutputLabel = '$cleanName (HDMI Theater Auto +65 ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = 65;
    } else {
      mixer.outputName = cleanName;
      mixer.outputType = 'builtin';
      mixer.detectedOutputLabel = '$cleanName (Auto 0 ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = 0;
    }
    _learnedWarmupBiasMs = 0;
    _reportAudioOutputToHost();
    notifyListeners();
  }

  void _reportAudioOutputToHost() {
    if (!isConnected) return;
    _channel?.sink.add(jsonEncode({
      'type': 'OUTPUT_CHANGED',
      'outputName': mixer.outputName,
      'outputType': mixer.outputType,
      'hardwareLatencyMs': mixer.btOffsetMs,
    }));
  }

  void setAutoSyncEnabled(bool enabled) {
    mixer.autoSyncEnabled = enabled;
    if (enabled) {
      if (Platform.isAndroid) {
        NativeBridge.getCurrentAudioOutput().then((info) {
          if (info != null) _applyNativeOutputInfo(info);
        });
      } else {
        _autoCalibrateDesktopDevice(player.state.audioDevice);
      }
    }
    notifyListeners();
  }

  void setSyncHardwareVolume(bool enabled) {
    syncHardwareVolume = enabled;
    if (enabled && isConnected) {
      _lastSyncedHwVol = -1.0;
      _applyEffectiveVolume(pushHardware: true);
    }
    notifyListeners();
  }

  void _onPrefsChanged() {
    _applyEffectiveVolume(pushHardware: isConnected);
    _updateBatteryEcoStatus();
    notifyListeners();
  }

  Future<void> _startHealthMonitor() async {
    await _pollDeviceHealth();
    _healthTimer = Timer.periodic(const Duration(seconds: 30), (_) => _pollDeviceHealth());
  }

  Future<void> _pollDeviceHealth() async {
    try {
      batteryLevel = await _battery.batteryLevel;
      final state = await _battery.batteryState;
      isCharging = state == BatteryState.charging || state == BatteryState.full;
    } catch (_) {
      batteryLevel = 100;
      isCharging = true;
    }
    _updateBatteryEcoStatus();

    if (isConnected) {
      _channel?.sink.add(jsonEncode({
        'type': 'HEALTH_UPDATE',
        'batteryLevel': batteryLevel,
        'isCharging': isCharging,
        'canRelay': _isEligibleForRelay(),
      }));
    }
    notifyListeners();
  }

  bool _isEligibleForRelay() {
    if (isLocalHostDevice) return false; // Host already serves directly; never double-load Host!
    if (!prefs.allowRelaySharing) return false;
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) return true;
    return isCharging || batteryLevel >= 40;
  }

  void _updateBatteryEcoStatus() {
    final lowBattery = !isCharging && batteryLevel <= 25;
    isEcoModeActive = prefs.ecoBatteryGuard && lowBattery;
    if (isEcoModeActive && _localRelayServer != null) {
      _stopLocalRelayServer();
    }
  }

  Future<void> _startDiscoveryListener() async {
    try {
      _discoveryListener = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        HostEngine.discoveryUdpPort,
        reuseAddress: true,
      );
      _discoveryListener!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _discoveryListener!.receive();
        if (dg == null) return;
        try {
          final map = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          if (map['app'] != 'ChorusHere') return;

          final hostId = (map['hostId'] ?? '').toString();
          if (hostId == ignoreHostInstanceId) return;

          final senderIp = dg.address.address;
          final advertisedIp = (map['ip'] ?? '').toString();
          final resolvedIp =
              (senderIp.isNotEmpty && senderIp != '127.0.0.1' && senderIp != '0.0.0.0')
                  ? senderIp
                  : advertisedIp;
          if (resolvedIp.isEmpty || resolvedIp == '127.0.0.1') return;

          final port = map['port'] as int? ?? HostEngine.wsHttpPort;
          final key = '$resolvedIp:$port';
          nearbyRooms[key] = DiscoveredRoom(
            hostId: hostId,
            hostName: map['host'] ?? 'Room',
            ip: resolvedIp,
            port: port,
            pin: (map['pin'] ?? '').toString(),
            peerCount: map['peers'] ?? 0,
            wifiSsid: map['ssid'] as String?,
            wifiPass: map['pass'] as String?,
            lastSeen: DateTime.now(),
          );
          nearbyRooms.removeWhere(
            (_, r) => DateTime.now().difference(r.lastSeen).inSeconds > 6,
          );
          notifyListeners();
        } catch (_) {}
      });
    } catch (_) {}
  }

  Future<void> connect({
    required String ip,
    required int port,
    required String pin,
    bool isHostSelf = false,
  }) async {
    final cleanIp = ip.trim();
    final cleanPin = pin.trim().toUpperCase();

    if (!isHostSelf && (cleanIp.isEmpty || cleanIp == '127.0.0.1')) {
      lastError = 'Invalid Host IP ($cleanIp). Connect devices to the same Wi-Fi/Hotspot.';
      notifyListeners();
      return;
    }

    await disconnect();
    lastError = null;
    await NativeBridge.bindWifiNetwork();
    await _pollDeviceHealth();
    connectedPin = cleanPin;
    isLocalHostDevice = isHostSelf || cleanIp == '127.0.0.1';
    _bestRttMs = 9999;
    clockOffsetMs = 0;
    _lastSyncedHwVol = -1.0;

    try {
      final ws = WebSocketChannel.connect(Uri.parse('ws://$cleanIp:$port'));
      await ws.ready.timeout(const Duration(seconds: 5));
      _channel = ws;

      _channel!.stream.listen(
        (message) async {
          if (message is List<int>) {
            _handleIncomingFramedAudio(Uint8List.fromList(message));
            return;
          }
          if (message is String) {
            final data = jsonDecode(message) as Map<String, dynamic>;
            await _handleServerMessage(data);
          }
        },
        onDone: () => disconnect(),
        onError: (e) {
          lastError = 'Connection lost: $e';
          disconnect();
        },
      );

      _channel!.sink.add(jsonEncode({
        'type': 'AUTH',
        'id': deviceId,
        'pin': connectedPin,
        'name': prefs.deviceName,
        'platform': Platform.operatingSystem.toUpperCase(),
        'batteryLevel': batteryLevel,
        'isCharging': isCharging,
        'canRelay': _isEligibleForRelay(),
        'outputName': mixer.outputName,
        'outputType': mixer.outputType,
        'hardwareLatencyMs': mixer.btOffsetMs,
      }));

      await _startLiveUdpAudioListener();

      for (int i = 0; i < 8; i++) {
        Future.delayed(Duration(milliseconds: 85 * i), _sendPing);
      }
      final pingInterval = isEcoModeActive
          ? const Duration(seconds: 15)
          : const Duration(seconds: 6);
      _clockPingTimer = Timer.periodic(pingInterval, (_) => _sendPing());
      await WakelockPlus.enable();
    } catch (_) {
      lastError =
          'Could not reach $cleanIp:$port. Check Wi-Fi/Hotspot and Windows Firewall.';
      notifyListeners();
    }
  }

  Future<void> _startLiveUdpAudioListener() async {
    try {
      _liveAudioUdpListener = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        HostEngine.liveAudioUdpPort,
        reuseAddress: true,
      );
      _liveAudioUdpListener!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _liveAudioUdpListener!.receive();
        if (dg == null || dg.data.length <= HostEngine.audioHeaderBytes) return;
        _handleIncomingFramedAudio(dg.data);
      });
    } catch (_) {}
  }

  void _handleIncomingFramedAudio(Uint8List packet) {
    if (packet.length <= HostEngine.audioHeaderBytes) return;
    final packetPin = utf8.decode(packet.sublist(0, 4)).trim().toUpperCase();
    if (packetPin != connectedPin) return;

    final frameType = packet[4];
    if (frameType == HostEngine.frameTypeMicVoice && micGranted) return;
    if (frameType == HostEngine.frameTypeSystemAudio && isLocalHostDevice) return;
    if (hostGlobalMuted || hostPeerMuted) return;

    _ensureLiveAudioOutReady();

    final header = ByteData.sublistView(packet, 0, HostEngine.audioHeaderBytes);
    final seq = header.getUint32(5, Endian.big);
    final playAtHostMs = header.getInt64(9, Endian.big);
    final pcmBytes = Uint8List.sublistView(packet, HostEngine.audioHeaderBytes);

    final playAtLocalMs = playAtHostMs - clockOffsetMs - effectiveLatencyOffsetMs;

    if (_liveQueue.isNotEmpty && seq < _liveQueue.firstKey()! - 200) {
      _liveQueue.clear();
    }
    _liveQueue[seq] = _TimedAudioFrame(playAtLocalMs, pcmBytes);

    while (_liveQueue.length > 45) {
      _liveQueue.remove(_liveQueue.firstKey());
    }

    _ensureLivePlayoutLoop();
  }

  void _ensureLivePlayoutLoop() {
    if (_livePlayTimer != null) return;
    _livePlayTimer = Timer.periodic(const Duration(milliseconds: 8), (_) {
      if (_liveQueue.isEmpty) return;
      final now = _nowMs();

      while (_liveQueue.isNotEmpty &&
          now - _liveQueue.values.first.playAtLocalMs > 130) {
        _liveQueue.remove(_liveQueue.firstKey());
      }

      while (_liveQueue.isNotEmpty &&
          _liveQueue.values.first.playAtLocalMs <= now + 6) {
        final frame = _liveQueue.remove(_liveQueue.firstKey())!;
        _playIncomingPcm16(frame.pcm);
      }
    });
  }

  void _flushAndStopLivePlayout() {
    _livePlayTimer?.cancel();
    _livePlayTimer = null;
    _liveQueue.clear();
    _releaseLiveAudioOut();
  }

  Future<void> _handleServerMessage(Map<String, dynamic> data) async {
    switch (data['type']) {
      case 'ERROR':
      case 'KICKED':
        lastError = data['msg']?.toString() ?? 'Disconnected by Host';
        await disconnect();
        notifyListeners();
        break;

      case 'AUTH_OK':
        isConnected = true;
        lastError = null;
        connectedRoomName = data['roomName'] ?? 'Room';
        currentTrackName = data['trackName'] ?? 'Waiting for music...';
        hostMasterVolume = (data['masterVolume'] as num?)?.toDouble() ?? 0.72;
        hostGlobalMuted = data['globalMuted'] == true;
        roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? 20;
        final stateStr = (data['playbackState'] ?? 'paused').toString();
        isLiveBroadcastReceiving = stateStr == 'live';
        _applyEffectiveVolume(pushHardware: true);

        if (data['localPath'] != null || data['downloadUrl'] != null) {
          await _loadTrackSource(
            localPath: data['localPath'] as String?,
            downloadUrl: data['downloadUrl'] as String?,
            version: data['trackVersion'] as int? ?? 1,
          );
          if (stateStr == 'playing') {
            final targetMs = (data['posMs'] as int) + effectiveLatencyOffsetMs;
            await player.seek(Duration(milliseconds: max<int>(0, targetMs)));
            await player.play();
            _applyEffectiveVolume(pushHardware: true);
            isPlaying = true;
          }
        }
        notifyListeners();
        break;

      case 'PONG':
        final now = _nowMs();
        final sendMs = data['clientSendMs'] as int;
        final hostMs = data['hostTimeMs'] as int;
        final rtt = now - sendMs;
        lastRttMs = rtt;
        final sampleOffset = hostMs - (sendMs + (rtt ~/ 2));

        if (rtt <= _bestRttMs + 4) {
          _bestRttMs = min<int>(_bestRttMs, rtt);
          clockOffsetMs = sampleOffset;
        } else if (rtt < 45) {
          clockOffsetMs = ((clockOffsetMs * 0.85) + (sampleOffset * 0.15)).round();
        }
        notifyListeners();
        break;

      case 'PEER_CONTROL':
        hostPeerVolume = (data['hostVolume'] as num?)?.toDouble() ?? hostPeerVolume;
        hostPeerMuted = data['hostMuted'] == true;
        hostTrimMs = (data['hostTrimMs'] as num?)?.toInt() ?? hostTrimMs;
        roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? roomMaxLatencyMs;
        final stereoIdx = (data['hostStereoMode'] as int?) ?? mixer.stereoMode.index;
        mixer.stereoMode = StereoMode.values[stereoIdx.clamp(0, 2)];
        _applyEffectiveVolume(pushHardware: true);
        await applyMixerSettings();
        notifyListeners();
        break;

      case 'LOAD_TRACK':
        currentTrackName = data['trackName'] ?? 'Track';
        isPlaying = false;
        isLiveBroadcastReceiving = false;
        _flushAndStopLivePlayout();
        _pendingPlayAt = null;
        trackPosition = Duration.zero;
        await _loadTrackSource(
          localPath: data['localPath'] as String?,
          downloadUrl: data['downloadUrl'] as String?,
          version: data['trackVersion'] as int? ?? 1,
        );
        notifyListeners();
        break;

      case 'PLAY_AT':
        roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? roomMaxLatencyMs;
        if (isCachingTrack) {
          _pendingPlayAt = data;
          return;
        }
        await _executePlayAt(data);
        break;

      case 'SEEK':
        final posMs = max<int>(0, data['posMs'] as int);
        await player.seek(Duration(milliseconds: posMs));
        trackPosition = Duration(milliseconds: posMs);
        notifyListeners();
        break;

      case 'PAUSE':
        await _forcePauseLocal();
        break;

      case 'STOP_ALL':
        await _forceStopAllLocal();
        break;

      case 'STATE_HEARTBEAT':
        hostMasterVolume = (data['masterVolume'] as num?)?.toDouble() ?? hostMasterVolume;
        hostGlobalMuted = data['globalMuted'] == true;
        roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? roomMaxLatencyMs;
        _applyEffectiveVolume(pushHardware: true);

        final hbState = (data['playbackState'] ?? 'paused').toString();

        if (hbState == 'stopped') {
          if (isPlaying || isLiveBroadcastReceiving) {
            await _forceStopAllLocal();
          }
          return;
        }
        if (hbState == 'paused') {
          if (isPlaying || player.state.playing) {
            await _forcePauseLocal();
          }
          return;
        }
        if (hbState == 'playing' && !isCachingTrack && hasCachedTrack) {
          final hostPosMs = data['posMs'] as int;
          final hostTimeMs = data['hostTimeMs'] as int;
          final localHostNow = _nowMs() + clockOffsetMs;
          final expectedPosMs =
              hostPosMs + (localHostNow - hostTimeMs) + effectiveLatencyOffsetMs;

          if (!isPlaying || !player.state.playing) {
            await player.seek(Duration(milliseconds: max<int>(0, expectedPosMs)));
            await player.setRate(1.0);
            await player.play();
            isPlaying = true;
            notifyListeners();
            return;
          }

          final actualPosMs = player.state.position.inMilliseconds;
          final driftMs = expectedPosMs - actualPosMs;

          if (driftMs.abs() > 50) {
            await player.setRate(1.0);
            await player.seek(Duration(milliseconds: max<int>(0, expectedPosMs)));
          } else if (driftMs.abs() > 8) {
            await player.setRate(driftMs > 0 ? 1.012 : 0.988);
          } else {
            await player.setRate(1.0);
          }
        }
        break;

      case 'LIVE_BROADCAST_STATE':
        isLiveBroadcastReceiving = data['active'] == true;
        roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? roomMaxLatencyMs;
        _flushAndStopLivePlayout();
        if (isLiveBroadcastReceiving) {
          await _forcePauseLocal();
          currentTrackName = data['label'] ?? 'Live System Audio';
        } else {
          if ((data['label'] ?? '').toString().isNotEmpty) {
            currentTrackName = data['label'];
          }
          try {
            await player.setAudioDevice(AudioDevice.auto());
            if (_cachedTrackFilePath != null && await File(_cachedTrackFilePath!).exists()) {
              await player.open(Media(_cachedTrackFilePath!), play: false);
              await applyMixerSettings();
              _applyEffectiveVolume(pushHardware: false);
            }
          } catch (_) {}
        }
        notifyListeners();
        break;

      case 'MIC_GRANTED':
        micGranted = data['allowed'] == true;
        micRequested = false;
        if (micGranted) {
          await _startMicStream();
        } else {
          await _stopMicStream();
        }
        notifyListeners();
        break;

      case 'VOICE_STATE':
        isSomeoneSpeaking = data['speaking'] == true;
        activeSpeakerName = data['speakerName'];
        if (!isSomeoneSpeaking && !isLiveBroadcastReceiving) {
          _flushAndStopLivePlayout();
        }
        _applyEffectiveVolume(pushHardware: false);
        notifyListeners();
        break;

      case 'PEERS':
        peers = (data['list'] as List)
            .map((e) => ConnectedPeer.fromJson(Map<String, dynamic>.from(e)))
            .toList();
        notifyListeners();
        break;
    }
  }

  Future<void> _forcePauseLocal() async {
    _pendingPlayAt = null;
    _scheduledPlayTimer?.cancel();
    await player.pause();
    isPlaying = false;
    notifyListeners();
  }

  Future<void> _forceStopAllLocal() async {
    _pendingPlayAt = null;
    _scheduledPlayTimer?.cancel();
    _flushAndStopLivePlayout();
    await player.pause();
    await player.seek(Duration.zero);
    isPlaying = false;
    isLiveBroadcastReceiving = false;
    trackPosition = Duration.zero;
    notifyListeners();
  }

  Future<void> _executePlayAt(Map<String, dynamic> data) async {
    if (player.state.playlist.medias.isEmpty &&
        _cachedTrackFilePath != null &&
        await File(_cachedTrackFilePath!).exists()) {
      await player.open(Media(_cachedTrackFilePath!), play: false);
      await applyMixerSettings();
    }

    final posMs = data['posMs'] as int;
    final startAtHostMs = data['startAtHostMs'] as int;
    final localStartMs = startAtHostMs - clockOffsetMs - effectiveLatencyOffsetMs;
    final delayMs = localStartMs - _nowMs();

    _scheduledPlayTimer?.cancel();
    if (delayMs > 12) {
      await player.seek(Duration(milliseconds: max<int>(0, posMs)));
      _scheduledPlayTimer = Timer(Duration(milliseconds: delayMs), () async {
        await player.setRate(1.0);
        await player.play();
        _applyEffectiveVolume(pushHardware: true);
        isPlaying = true;
        notifyListeners();
        _scheduleWarmupSelfCheck(posMs, startAtHostMs);
      });
    } else {
      final catchupPos = max<int>(0, posMs + (-delayMs));
      await player.seek(Duration(milliseconds: catchupPos));
      await player.setRate(1.0);
      await player.play();
      _applyEffectiveVolume(pushHardware: true);
      isPlaying = true;
      notifyListeners();
      _scheduleWarmupSelfCheck(posMs, startAtHostMs);
    }
  }

  /// Auto-learns older phone decoder startup lag 450ms after playback begins.
  void _scheduleWarmupSelfCheck(int startPosMs, int startAtHostMs) {
    Future.delayed(const Duration(milliseconds: 450), () async {
      if (!isPlaying || !isConnected || !mixer.autoSyncEnabled) return;
      final localHostNow = _nowMs() + clockOffsetMs;
      final expectedMs = startPosMs + (localHostNow - startAtHostMs) + effectiveLatencyOffsetMs;
      final actualMs = player.state.position.inMilliseconds;
      final startupError = expectedMs - actualMs;
      if (startupError.abs() > 25 && startupError.abs() < 220) {
        _learnedWarmupBiasMs = (_learnedWarmupBiasMs + (startupError ~/ 2)).clamp(-120, 150);
        await player.seek(Duration(milliseconds: max<int>(0, expectedMs)));
      }
    });
  }

  /// Opens Host's local file directly (ZERO HTTP self-download/RAM spike!)
  /// or streams guest tracks cleanly to temp disk cache.
  Future<void> _loadTrackSource({
    String? localPath,
    String? downloadUrl,
    required int version,
  }) async {
    isCachingTrack = true;
    notifyListeners();
    try {
      // Fast path for Host device: open original file directly!
      if (localPath != null && await File(localPath).exists()) {
        _cachedTrackFilePath = localPath;
        _cachedTrackVersion = version;
        await player.open(Media(localPath), play: false);
        await applyMixerSettings();
        _applyEffectiveVolume(pushHardware: false);
        return;
      }

      if (downloadUrl == null) return;
      final tempDir = await getTemporaryDirectory();
      // Remove stale older track cache files so storage never fills up
      for (final entity in tempDir.listSync()) {
        if (entity is File &&
            entity.path.contains('chorushere_track_v') &&
            !entity.path.endsWith('v$version.audio')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }

      final localFile = File('${tempDir.path}/chorushere_track_v$version.audio');
      if (_cachedTrackVersion != version || !await localFile.exists()) {
        final httpClient = HttpClient()..connectionTimeout = const Duration(seconds: 8);
        try {
          final req = await httpClient.getUrl(Uri.parse(downloadUrl));
          final resp = await req.close();
          if (resp.statusCode == 200) {
            final sink = localFile.openWrite();
            await resp.pipe(sink);
          }
        } finally {
          httpClient.close(force: true);
        }
      }

      _cachedTrackFilePath = localFile.path;
      _cachedTrackVersion = version;
      await player.open(Media(localFile.path), play: false);
      await applyMixerSettings();
      _applyEffectiveVolume(pushHardware: false);

      if (_isEligibleForRelay() && !isEcoModeActive) {
        await _startLocalRelayServer(localFile.path);
      }
    } catch (_) {
      if (downloadUrl != null) {
        await player.open(Media(downloadUrl), play: false);
        await applyMixerSettings();
        _applyEffectiveVolume(pushHardware: false);
      }
    } finally {
      isCachingTrack = false;
      notifyListeners();
      if (_pendingPlayAt != null) {
        final pending = _pendingPlayAt!;
        _pendingPlayAt = null;
        await _executePlayAt(pending);
      }
    }
  }

  Future<String?> _resolveLocalLanIp() async {
    try {
      final wifiIp = await NetworkInfo().getWifiIP();
      if (wifiIp != null && wifiIp.isNotEmpty && wifiIp != '127.0.0.1' && wifiIp != '0.0.0.0') {
        return wifiIp;
      }
    } catch (_) {}
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.address.startsWith('192.168.') || addr.address.startsWith('10.')) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _startLocalRelayServer(String filePath) async {
    await _stopLocalRelayServer();
    try {
      final ip = await _resolveLocalLanIp();
      if (ip == null) return;
      _localRelayServer = await shelf_io.serve(
        (Request req) async {
          final f = File(filePath);
          if (!await f.exists()) return Response.notFound('Missing');
          return Response.ok(
            f.openRead(),
            headers: {
              'Content-Type': 'audio/mpeg',
              'Content-Length': '${await f.length()}',
            },
          );
        },
        InternetAddress.anyIPv4,
        0,
      );
      isServingAsRelay = true;
      _channel?.sink.add(jsonEncode({
        'type': 'RELAY_READY',
        'relayUrl': 'http://$ip:${_localRelayServer!.port}/relay',
      }));
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _stopLocalRelayServer() async {
    await _localRelayServer?.close(force: true);
    _localRelayServer = null;
    isServingAsRelay = false;
  }

  Future<void> applyMixerSettings() async {
    try {
      final filterChain = mixer.buildMpvFilterChain();
      if (player.platform is NativePlayer) {
        await (player.platform as NativePlayer).setProperty('af', filterChain);
      }
    } catch (_) {}
    _reportAudioOutputToHost();
    notifyListeners();
  }

  void applyPreset(String preset) {
    mixer.presetName = preset;
    switch (preset) {
      case 'Deep Bass':
        mixer.bassDb = 7.0;
        mixer.midDb = 0.0;
        mixer.trebleDb = 1.5;
        mixer.clarityEnhancer = true;
        break;
      case 'Vocal Clarity':
        mixer.bassDb = -2.0;
        mixer.midDb = 5.5;
        mixer.trebleDb = 3.0;
        mixer.clarityEnhancer = true;
        break;
      case 'Warm Lounge':
        mixer.bassDb = 3.0;
        mixer.midDb = 1.0;
        mixer.trebleDb = -1.5;
        mixer.clarityEnhancer = false;
        break;
      case 'Party Boost':
        mixer.bassDb = 6.0;
        mixer.midDb = 2.0;
        mixer.trebleDb = 5.0;
        mixer.clarityEnhancer = true;
        break;
      default:
        mixer.bassDb = 0.0;
        mixer.midDb = 0.0;
        mixer.trebleDb = 0.0;
        mixer.clarityEnhancer = false;
    }
    applyMixerSettings();
  }

  void setVolume(double v) {
    userVolume = v.clamp(0.0, 1.0);
    _applyEffectiveVolume(pushHardware: isConnected);
    notifyListeners();
  }

  double _computeEffectiveGain() {
    if (hostGlobalMuted || hostPeerMuted) return 0.0;
    double base = userVolume * hostMasterVolume * hostPeerVolume;
    if (prefs.safeVolumeGuard) base = min<double>(base, 0.85);
    if (isSomeoneSpeaking) base *= 0.22;
    return base.clamp(0.0, 1.0);
  }

  void _applyEffectiveVolume({required bool pushHardware}) {
    final double target = _computeEffectiveGain();
    if (pushHardware && isConnected && syncHardwareVolume) {
      // Align actual OS hardware media volume on Android & Windows, keep software mixer clean
      if ((target - _lastSyncedHwVol).abs() >= 0.02 || target == 0.0) {
        _lastSyncedHwVol = target;
        NativeBridge.setSystemVolume(target);
      }
      player.setVolume(target <= 0.001 ? 0.0 : (isSomeoneSpeaking ? 25.0 : 100.0));
    } else {
      player.setVolume(target * 100.0);
    }
  }

  void requestMic() {
    if (!isConnected) return;
    micRequested = true;
    _channel?.sink.add(jsonEncode({'type': 'MIC_REQUEST'}));
    notifyListeners();
  }

  Future<void> releaseMic() async {
    await _stopMicStream();
    micGranted = false;
    micRequested = false;
    _channel?.sink.add(jsonEncode({'type': 'MIC_STOP'}));
    notifyListeners();
  }

  Future<void> _startMicStream() async {
    try {
      if (!await _micRecorder.hasPermission()) return;
      final stream = await _micRecorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 44100,
          numChannels: 1,
          echoCancel: true,
          noiseSuppress: true,
        ),
      );
      _micSub = stream.listen((Uint8List chunk) {
        if (isConnected && micGranted) {
          _channel?.sink.add(chunk);
        }
      });
    } catch (e) {
      lastError = 'Microphone capture error: $e';
      notifyListeners();
    }
  }

  Future<void> _stopMicStream() async {
    await _micSub?.cancel();
    _micSub = null;
    if (await _micRecorder.isRecording()) {
      await _micRecorder.stop();
    }
  }

  void _playIncomingPcm16(Uint8List bytes) {
    final gain = _computeEffectiveGain();
    if (gain <= 0.001) return;
    final byteData = ByteData.sublistView(bytes);
    final count = bytes.length ~/ 2;
    final floats = Float32List(count);
    final double softwareGain = syncHardwareVolume ? 0.90 : gain;
    for (int i = 0; i < count; i++) {
      final raw = (byteData.getInt16(i * 2, Endian.little) / 32768.0) * softwareGain;
      floats[i] = raw.clamp(-0.90, 0.90);
    }
    _liveAudioOut.push(floats);
  }

  Future<void> clearTempCache() async {
    final tempDir = await getTemporaryDirectory();
    for (final entity in tempDir.listSync()) {
      if (entity is File &&
          (entity.path.contains('chorushere_track_') ||
              entity.path.contains('picked_'))) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
    _cachedTrackFilePath = null;
    _cachedTrackVersion = -1;
    notifyListeners();
  }

  void _sendPing() {
    _channel?.sink.add(jsonEncode({'type': 'PING', 'clientSendMs': _nowMs()}));
  }

  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  Future<void> disconnect() async {
    _clockPingTimer?.cancel();
    _scheduledPlayTimer?.cancel();
    _flushAndStopLivePlayout();
    _pendingPlayAt = null;
    await _stopMicStream();
    await _stopLocalRelayServer();
    _liveAudioUdpListener?.close();
    _liveAudioUdpListener = null;
    await player.stop();
    await _channel?.sink.close();
    _channel = null;
    isConnected = false;
    isLocalHostDevice = false;
    isPlaying = false;
    isLiveBroadcastReceiving = false;
    micGranted = false;
    micRequested = false;
    hostMasterVolume = 0.72;
    hostGlobalMuted = false;
    hostPeerVolume = 1.0;
    hostPeerMuted = false;
    hostTrimMs = 0;
    _lastSyncedHwVol = -1.0;
    trackPosition = Duration.zero;
    trackDuration = Duration.zero;
    await WakelockPlus.disable();
    notifyListeners();
  }

  @override
  void dispose() {
    prefs.removeListener(_onPrefsChanged);
    _audioDeviceSub?.cancel();
    _nativeOutputSub?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _completedSub?.cancel();
    _healthTimer?.cancel();
    _discoveryListener?.close();
    disconnect();
    _micRecorder.dispose();
    player.dispose();
    super.dispose();
  }
}

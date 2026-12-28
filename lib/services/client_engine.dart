import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:battery_plus/battery_plus.dart';
import 'package:cryptography/cryptography.dart';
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
import 'app_logger.dart';
import 'host_engine.dart';
import 'native_bridge.dart';
import 'preferences_service.dart';
import 'security_service.dart';

class _TimedAudioFrame {
  final int playAtLocalMs;
  final int frameType;
  final Uint8List pcm;
  _TimedAudioFrame(this.playAtLocalMs, this.frameType, this.pcm);
}

class ClientEngine extends ChangeNotifier {
  static const Map<String, String> _securityHeaders = {
    'X-Content-Type-Options': 'nosniff',
    'X-Frame-Options': 'DENY',
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'no-referrer',
  };

  final PreferencesService prefs;
  final String ignoreHostInstanceId;
  final String deviceId = const Uuid().v4();
  final Player player = Player();
  final AudioRecorder _micRecorder = AudioRecorder();
  final AudioStream _liveAudioOut = getAudioStream();
  final Battery _battery = Battery();

  final NonceReplayGuard _controlReplayGuard = NonceReplayGuard(maxEntries: 512);
  final NonceReplayGuard _audioReplayGuard = NonceReplayGuard(maxEntries: 2048);

  bool _isLiveAudioOutInitialized = false;
  bool _livePlayoutPrimed = false;

  SimpleKeyPair? _ephemeralKeyPair;
  SecretKey? _sessionKey;
  Uint8List _roomRoutingTag = Uint8List(4);
  String _httpAuthToken = '';
  String? _reconnectToken;
  String _connectedRoomId = '';
  String _pendingCredential = '';
  String _pendingAuthMode = 'pin';

  bool _userRequestedMic = false;
  Future<void> _micEncryptChain = Future<void>.value();
  int _queuedMicChunks = 0;

  int _connGen = 0;
  int _lastServerActivityMs = 0;
  String _lastHostIp = '';
  int _lastHostPort = HostEngine.wsHttpPort;
  bool _intentionalDisconnect = false;
  bool _hostShutDown = false;
  bool isReconnecting = false;
  bool isPendingApproval = false;
  String? statusNotice;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;
  Timer? _watchdogTimer;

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
  StreamSubscription<String>? _networkEventSub;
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
  String? lastError;
  String? _cachedTrackFilePath;
  int _cachedTrackVersion = -1;
  Map<String, dynamic>? _pendingPlayAt;

  bool syncHardwareVolume = true;
  double _lastSyncedHwVol = -1.0;
  double hostMasterVolume = 0.72;
  bool hostGlobalMuted = false;
  double hostPeerVolume = 1.0;
  bool hostPeerMuted = false;
  int hostTrimMs = 0;
  int roomMaxLatencyMs = 20;
  int _learnedWarmupBiasMs = 0;

  int clockOffsetMs = 0;
  int lastRttMs = 0;
  int _bestRttMs = 9999;

  Duration trackPosition = Duration.zero;
  Duration trackDuration = Duration.zero;

  int batteryLevel = 100;
  bool isCharging = false;
  bool isEcoModeActive = false;
  bool isServingAsRelay = false;

  double userVolume = 1.0;
  final MixerSettings mixer = MixerSettings();
  String currentTrackName = 'Ready to connect';
  String? activeSpeakerName;
  bool isSomeoneSpeaking = false;
  bool micRequested = false;
  bool micGranted = false;
  List<ConnectedPeer> peers = [];
  final Map<String, DiscoveredRoom> nearbyRooms = {};

  bool get hasCachedTrack => _cachedTrackFilePath != null;
  bool get isEncryptedSession => _sessionKey != null && isConnected;
  bool get hasSavedCalibration => prefs.getCalibratedOffsetMs(mixer.outputName) != null;
  int get effectiveLatencyOffsetMs =>
      mixer.btOffsetMs + hostTrimMs + _learnedWarmupBiasMs;

  ClientEngine(this.prefs, {required this.ignoreHostInstanceId}) {
    prefs.addListener(_onPrefsChanged);
    _applyEffectiveVolume(pushHardware: false);
    _startDiscoveryListener();
    _startHealthMonitor();
    _initAudioOutputMonitoring();
    _initNetworkEventListener();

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
        if (isLocalHostDevice) onHostTrackFinished?.call();
      }
    });
  }

  void _initNetworkEventListener() {
    NativeBridge.init();
    _networkEventSub = NativeBridge.networkEventStream.listen((event) {
      AppLogger.info('NET', 'OS network event: $event');
      if (event == 'wifi_lost') {
        if (isConnected && !isLocalHostDevice) _handleSocketClosed(_connGen);
      } else if (event == 'wifi_available') {
        if (isReconnecting && !_intentionalDisconnect && !_hostShutDown && _reconnectToken != null) {
          _reconnectTimer?.cancel();
          _reconnectTimer = Timer(const Duration(milliseconds: 700), () {
            if (_intentionalDisconnect || _hostShutDown || _reconnectToken == null) return;
            connect(
              ip: _lastHostIp,
              port: _lastHostPort,
              credential: _reconnectToken!,
              authMode: 'reconnect',
            );
          });
        }
      }
    });
  }

  void _ensureLiveAudioOutReady() {
    if (_isLiveAudioOutInitialized) return;
    try {
      _liveAudioOut.init(
        sampleRate: 44100,
        channels: 1,
        bufferMilliSec: 180,
        waitingBufferMilliSec: 35,
      );
      _liveAudioOut.resume();
      _isLiveAudioOutInitialized = true;
    } catch (e) {
      AppLogger.error('AUDIO', 'Failed initializing live PCM stream', e);
    }
  }

  void _releaseLiveAudioOut() {
    if (!_isLiveAudioOutInitialized) return;
    try {
      _liveAudioOut.uninit();
    } catch (_) {}
    _isLiveAudioOutInitialized = false;
    _livePlayoutPrimed = false;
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
    final saved = prefs.getCalibratedOffsetMs(info.name);
    if (saved != null) {
      mixer.detectedOutputLabel = '${info.name} (Calibrated ${saved >= 0 ? "+" : ""}$saved ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = saved;
    } else {
      mixer.detectedOutputLabel = '${info.name} (Est. +${info.latencyMs} ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = info.latencyMs;
    }
    _learnedWarmupBiasMs = 0;
    _reportAudioOutputToHost();
    notifyListeners();
  }

  void _autoCalibrateDesktopDevice(AudioDevice device) {
    final descriptor = '${device.name} ${device.description}'.toLowerCase();
    final cleanName = device.description.isNotEmpty ? device.description : 'PC Speaker';

    const theaterBtKeywords = [
      'soundbar', 'bar', 'theater', 'theatre', 'home', 'avr',
      'jbl', 'boat', 'sony', 'bose', 'lg', 'samsung',
    ];
    const btKeywords = [
      'bluetooth', 'a2dp', 'buds', 'airpods', 'headset', 'earbuds',
      'wireless', 'tws', 'hands-free',
    ];
    const hdmiKeywords = ['hdmi', 'spdif', 'optical', 'displayport', 'tv', 'digital audio'];

    final bool isBt = btKeywords.any((k) => descriptor.contains(k));
    final bool isTheaterName = theaterBtKeywords.any((k) => descriptor.contains(k));

    int estimatedMs = 0;
    String type = 'builtin';
    if (isBt && isTheaterName) {
      type = 'bluetooth';
      estimatedMs = 250;
    } else if (isBt) {
      type = 'bluetooth';
      estimatedMs = 185;
    } else if (hdmiKeywords.any((k) => descriptor.contains(k))) {
      type = 'theater';
      estimatedMs = 60;
    }

    mixer.outputName = cleanName;
    mixer.outputType = type;

    final saved = prefs.getCalibratedOffsetMs(cleanName);
    if (saved != null) {
      mixer.detectedOutputLabel = '$cleanName (Calibrated ${saved >= 0 ? "+" : ""}$saved ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = saved;
    } else {
      mixer.detectedOutputLabel = '$cleanName (Est. +$estimatedMs ms)';
      if (mixer.autoSyncEnabled) mixer.btOffsetMs = estimatedMs;
    }
    _learnedWarmupBiasMs = 0;
    _reportAudioOutputToHost();
    notifyListeners();
  }

  Future<void> saveCurrentOutputTrim() async {
    final total = (mixer.btOffsetMs + hostTrimMs).clamp(-250, 500);
    await prefs.saveCalibratedOffsetMs(mixer.outputName, total);
    mixer.btOffsetMs = total;
    mixer.detectedOutputLabel =
        '${mixer.outputName} (Calibrated ${total >= 0 ? "+" : ""}$total ms)';
    _reportAudioOutputToHost();
    notifyListeners();
  }

  void _reportAudioOutputToHost() {
    if (!isConnected) return;
    _sendEncrypted({
      'type': 'OUTPUT_CHANGED',
      'outputName': mixer.outputName,
      'outputType': mixer.outputType,
      'hardwareLatencyMs': mixer.btOffsetMs,
      'rttMs': lastRttMs,
    });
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
    _healthTimer = Timer.periodic(const Duration(seconds: 25), (_) => _pollDeviceHealth());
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
      _sendEncrypted({
        'type': 'HEALTH_UPDATE',
        'batteryLevel': batteryLevel,
        'isCharging': isCharging,
        'canRelay': _isEligibleForRelay(),
        'rttMs': lastRttMs,
      });
    }
    notifyListeners();
  }

  bool _isEligibleForRelay() {
    if (isLocalHostDevice) return false;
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
          final resolvedIp = ChorusSecurity.isValidPrivateLanIp(senderIp)
              ? senderIp
              : advertisedIp;
          if (!ChorusSecurity.isValidPrivateLanIp(resolvedIp)) return;

          final port = (map['port'] as int? ?? HostEngine.wsHttpPort);
          if (port < 1024 || port > 65535) return;

          final key = '$resolvedIp:$port';
          nearbyRooms[key] = DiscoveredRoom(
            hostId: hostId,
            roomId: (map['roomId'] ?? '').toString(),
            hostName: ChorusSecurity.sanitizeLabel(map['host']?.toString(), fallback: 'Room'),
            ip: resolvedIp,
            port: port,
            peerCount: (map['peers'] as num?)?.toInt() ?? 0,
            maxPeers: (map['maxPeers'] as num?)?.toInt() ?? 100,
            requireApproval: map['requireApproval'] != false,
            lastSeen: DateTime.now(),
          );
          nearbyRooms.removeWhere(
            (_, r) => DateTime.now().difference(r.lastSeen).inSeconds > 6,
          );
          notifyListeners();
        } catch (_) {}
      });
    } catch (e) {
      AppLogger.warn('NET', 'Discovery listener bind warning: $e');
    }
  }

  /// Strict LAN-only connect with multi-retry handshake (blocks public IPs / malicious QR links).
  Future<void> connect({
    required String ip,
    required int port,
    required String credential,
    String authMode = 'pin',
    bool isHostSelf = false,
    int maxRetries = 1,
  }) async {
    final cleanIp = ip.trim();
    final cleanCred = credential.trim();

    if (port < 1024 || port > 65535) {
      lastError = 'Invalid room port. Use a valid local ChorusHere Host.';
      notifyListeners();
      return;
    }
    if (!isHostSelf && !ChorusSecurity.isValidPrivateLanIp(cleanIp)) {
      lastError = 'Only private local Wi-Fi/Hotspot IPs (192.168.x.x / 10.x.x.x) are allowed.';
      AppLogger.warn('SEC', 'Blocked non-LAN connect target: $cleanIp');
      notifyListeners();
      return;
    }
    if (cleanCred.isEmpty) {
      lastError = 'Enter the 6-digit Room PIN or scan the Host QR code.';
      notifyListeners();
      return;
    }

    final int myGen = ++_connGen;
    _reconnectTimer?.cancel();
    await _closeTransportOnly();
    if (myGen != _connGen) return;

    _intentionalDisconnect = false;
    _hostShutDown = false;
    isPendingApproval = false;
    lastError = null;
    statusNotice = authMode == 'reconnect'
        ? 'Reconnecting securely (attempt $_reconnectAttempt)...'
        : 'Establishing encrypted handshake...';

    _lastHostIp = cleanIp;
    _lastHostPort = port;
    _pendingCredential = cleanCred;
    _pendingAuthMode = authMode;
    isLocalHostDevice = isHostSelf || cleanIp == '127.0.0.1';

    await _pollDeviceHealth();
    if (myGen != _connGen) return;

    _bestRttMs = 9999;
    clockOffsetMs = 0;
    _lastSyncedHwVol = -1.0;
    notifyListeners();

    WebSocketChannel? openedWs;
    Object? lastConnectErr;

    for (int attempt = 1; attempt <= maxRetries; attempt++) {
      if (myGen != _connGen) return;
      if (!isLocalHostDevice) await NativeBridge.bindWifiNetwork();
      if (maxRetries > 1) {
        statusNotice = 'Connecting to $cleanIp ($attempt/$maxRetries)...';
        notifyListeners();
      }
      try {
        final ws = WebSocketChannel.connect(Uri.parse('ws://$cleanIp:$port'));
        await ws.ready.timeout(const Duration(seconds: 4));
        openedWs = ws;
        break;
      } catch (e) {
        lastConnectErr = e;
        if (attempt < maxRetries) {
          await Future.delayed(const Duration(milliseconds: 900));
        }
      }
    }

    if (myGen != _connGen) {
      try {
        await openedWs?.sink.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
      return;
    }

    if (openedWs == null) {
      AppLogger.warn('NET', 'Connect failed to $cleanIp:$port ($lastConnectErr)');
      if (isReconnecting) {
        _scheduleAutoReconnect();
      } else {
        statusNotice = null;
        lastError =
            'Could not reach $cleanIp:$port. Confirm both devices are on the same Wi-Fi/Hotspot and Windows Firewall allows ChorusHere.';
        notifyListeners();
      }
      return;
    }

    _channel = openedWs;
    _lastServerActivityMs = _nowMs();
    Future<void> msgChain = Future<void>.value();

    _channel!.stream.listen(
      (dynamic message) {
        if (myGen != _connGen) return;
        _lastServerActivityMs = _nowMs();
        if (message is List<int>) {
          _handleIncomingEncryptedAudio(Uint8List.fromList(message));
          return;
        }
        if (message is String) {
          msgChain = msgChain.then((_) => _handleRawServerText(message, myGen));
        }
      },
      onDone: () => _handleSocketClosed(myGen),
      onError: (Object err) {
        AppLogger.warn('NET', 'Client socket error: $err');
        _handleSocketClosed(myGen);
      },
    );

    await _startLiveUdpAudioListener();
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _handleRawServerText(String rawText, int gen) async {
    if (gen != _connGen) return;
    if (_sessionKey == null) {
      JsonMap data;
      try {
        data = jsonDecode(rawText) as JsonMap;
      } catch (_) {
        return;
      }
      await _handleHandshakeMessage(data, gen);
      return;
    }

    final decrypted = await ChorusSecurity.decryptControlMessage(
      rawText,
      _sessionKey!,
      _connectedRoomId,
      replayGuard: _controlReplayGuard,
    );
    if (gen != _connGen || decrypted == null) return;
    await _handleEncryptedServerMessage(decrypted);
  }

  Future<void> _handleHandshakeMessage(JsonMap data, int gen) async {
    if (gen != _connGen) return;
    final type = data['type'];

    if (type == 'CHALLENGE') {
      final nonce = (data['nonce'] ?? '').toString();
      final rId = (data['roomId'] ?? '').toString();
      if (nonce.isEmpty || rId.isEmpty) return;

      _connectedRoomId = rId;
      _ephemeralKeyPair = await ChorusSecurity.generateEcdhKeyPair();
      final pub = await _ephemeralKeyPair!.extractPublicKey();
      final proof = await ChorusSecurity.computeAuthProof(
        credential: _pendingCredential,
        challengeNonce: nonce,
        roomId: rId,
        deviceId: deviceId,
      );
      if (gen != _connGen) return;

      _channel?.sink.add(jsonEncode({
        'type': 'AUTH_RESPONSE',
        'id': deviceId,
        'authMode': _pendingAuthMode,
        'proof': proof,
        'clientPubKey': base64UrlEncode(pub.bytes),
        'name': prefs.deviceName,
        'platform': Platform.operatingSystem.toUpperCase(),
        'batteryLevel': batteryLevel,
        'isCharging': isCharging,
        'canRelay': _isEligibleForRelay(),
        'outputName': mixer.outputName,
        'outputType': mixer.outputType,
        'hardwareLatencyMs': mixer.btOffsetMs,
      }));
    } else if (type == 'PENDING_APPROVAL') {
      isPendingApproval = true;
      statusNotice = (data['msg'] ?? 'Waiting for Host to tap Admit...').toString();
      notifyListeners();
    } else if (type == 'ERROR') {
      _hostShutDown = true;
      isPendingApproval = false;
      isReconnecting = false;
      statusNotice = null;
      lastError = (data['msg'] ?? 'Authentication rejected by Host.').toString();
      await _closeTransportOnly();
      notifyListeners();
    } else if (type == 'AUTH_OK') {
      final hostPub = (data['hostPubKey'] ?? '').toString();
      final wrappedSecrets = (data['wrappedSecrets'] ?? '').toString();
      final rId = (data['roomId'] ?? _connectedRoomId).toString();
      final kp = _ephemeralKeyPair;
      _ephemeralKeyPair = null;

      if (kp == null || hostPub.isEmpty || wrappedSecrets.isEmpty) {
        lastError = 'Invalid cryptographic handshake from Host.';
        await disconnect();
        return;
      }

      final secrets = await ChorusSecurity.unwrapSessionSecrets(
        clientKeyPair: kp,
        hostPublicKeyB64: hostPub,
        encryptedPayloadB64: wrappedSecrets,
        roomId: rId,
      );
      if (gen != _connGen) return;
      if (secrets == null) {
        lastError = 'Failed to verify encrypted session key from Host.';
        await disconnect();
        return;
      }

      final keyBytes = base64Url.decode((secrets['audioKey'] ?? '').toString());
      _sessionKey = SecretKey(keyBytes);
      _httpAuthToken = (secrets['httpToken'] ?? '').toString();
      _reconnectToken = (secrets['reconnectToken'] ?? '').toString();
      _connectedRoomId = rId;
      _roomRoutingTag = await ChorusSecurity.deriveRoomRoutingTag(rId);
      _controlReplayGuard.clear();
      _audioReplayGuard.clear();

      isConnected = true;
      isPendingApproval = false;
      isReconnecting = false;
      _reconnectAttempt = 0;
      _lastServerActivityMs = _nowMs();
      statusNotice = null;
      lastError = null;
      connectedRoomName = ChorusSecurity.sanitizeLabel(data['roomName']?.toString(), fallback: 'Room');
      currentTrackName = (data['trackName'] ?? 'Waiting for music...').toString();
      hostMasterVolume = (data['masterVolume'] as num?)?.toDouble() ?? 0.72;
      hostGlobalMuted = data['globalMuted'] == true;
      roomMaxLatencyMs = (data['maxRoomLatencyMs'] as num?)?.toInt() ?? 20;
      final stateStr = (data['playbackState'] ?? 'paused').toString();
      isLiveBroadcastReceiving = stateStr == 'live';
      _applyEffectiveVolume(pushHardware: true);

      AppLogger.info('SEC', 'Connected to "$connectedRoomName" [Encrypted ChaCha20-Poly1305]');

      for (int i = 0; i < 6; i++) {
        Future.delayed(Duration(milliseconds: 90 * i), () {
          if (gen == _connGen && isConnected) _sendPing();
        });
      }
      final pingInterval = isEcoModeActive
          ? const Duration(seconds: 15)
          : const Duration(seconds: 6);
      _clockPingTimer?.cancel();
      _clockPingTimer = Timer.periodic(pingInterval, (_) {
        if (gen == _connGen && isConnected) _sendPing();
      });

      _watchdogTimer?.cancel();
      if (!isLocalHostDevice) {
        _watchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
          if (gen != _connGen || !isConnected) return;
          if (_nowMs() - _lastServerActivityMs > 8000) {
            AppLogger.warn('NET', 'Host silent >8s — recovering connection automatically');
            _handleSocketClosed(gen);
          }
        });
      }

      if (data['localPath'] != null || data['downloadUrl'] != null) {
        await _loadTrackSource(
          localPath: data['localPath'] as String?,
          downloadUrl: data['downloadUrl'] as String?,
          version: data['trackVersion'] as int? ?? 1,
        );
        if (stateStr == 'playing' && gen == _connGen) {
          final targetMs = (data['posMs'] as int) + effectiveLatencyOffsetMs;
          await player.seek(Duration(milliseconds: max<int>(0, targetMs)));
          await player.play();
          _applyEffectiveVolume(pushHardware: true);
          isPlaying = true;
        }
      }
      notifyListeners();
    }
  }

  Future<void> _handleSocketClosed(int gen) async {
    if (gen != _connGen) return;
    final wasAuthed = isConnected;
    _connGen++;
    await _closeTransportOnly();

    if (_intentionalDisconnect || _hostShutDown || isLocalHostDevice) {
      isReconnecting = false;
      statusNotice = null;
      notifyListeners();
      return;
    }

    if (wasAuthed && _reconnectToken != null && _lastHostIp.isNotEmpty) {
      _scheduleAutoReconnect();
    } else {
      statusNotice = null;
      notifyListeners();
    }
  }

  void _scheduleAutoReconnect() {
    if (_intentionalDisconnect || _hostShutDown || _reconnectToken == null) return;
    if (_reconnectAttempt >= 8) {
      isReconnecting = false;
      statusNotice = null;
      lastError = 'Could not reach Host after 8 retries. Check Wi-Fi and tap Join again.';
      notifyListeners();
      return;
    }

    const delays = [1, 2, 3, 5, 8, 10, 12, 15];
    final waitSec = delays[_reconnectAttempt.clamp(0, delays.length - 1)];
    _reconnectAttempt++;
    isReconnecting = true;
    statusNotice = 'Wi-Fi interrupted — reconnecting in ${waitSec}s (try $_reconnectAttempt/8)...';
    notifyListeners();

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: waitSec), () {
      if (_intentionalDisconnect || _hostShutDown || _reconnectToken == null) return;
      connect(
        ip: _lastHostIp,
        port: _lastHostPort,
        credential: _reconnectToken!,
        authMode: 'reconnect',
      );
    });
  }

  Future<void> _startLiveUdpAudioListener() async {
    _liveAudioUdpListener?.close();
    try {
      _liveAudioUdpListener = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        HostEngine.liveAudioUdpPort,
        reuseAddress: true,
      );
      _liveAudioUdpListener!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _liveAudioUdpListener!.receive();
        if (dg == null || dg.data.length <= 32) return;
        _handleIncomingEncryptedAudio(dg.data);
      });
    } catch (e) {
      AppLogger.warn('NET', 'Live UDP listener warning: $e');
    }
  }

  Future<void> _handleIncomingEncryptedAudio(Uint8List encryptedPacket) async {
    final key = _sessionKey;
    if (key == null || hostGlobalMuted || hostPeerMuted) return;

    final plain = await ChorusSecurity.decryptAudioPacket(
      packet: encryptedPacket,
      sessionKey: key,
      expectedRoutingTag: _roomRoutingTag,
      replayGuard: _audioReplayGuard,
    );
    if (plain == null || plain.length <= HostEngine.plainAudioHeaderBytes) return;

    final frameType = plain[0];
    if (frameType == HostEngine.frameTypeMicVoice && micGranted) return;
    if (frameType == HostEngine.frameTypeSystemAudio && isLocalHostDevice) return;
    if (frameType == HostEngine.frameTypeSystemAudio && isSomeoneSpeaking) return;

    if (frameType == HostEngine.frameTypeMicVoice) {
      _liveQueue.removeWhere((_, f) => f.frameType == HostEngine.frameTypeSystemAudio);
    }

    _ensureLiveAudioOutReady();

    final header = ByteData.sublistView(plain, 0, HostEngine.plainAudioHeaderBytes);
    final seq = header.getUint32(1, Endian.big);
    final playAtHostMs = header.getInt64(5, Endian.big);
    final pcmBytes = Uint8List.sublistView(plain, HostEngine.plainAudioHeaderBytes);

    final playAtLocalMs = playAtHostMs - clockOffsetMs - effectiveLatencyOffsetMs;

    if (_liveQueue.isNotEmpty && seq < _liveQueue.firstKey()! - 200) {
      _liveQueue.clear();
      _livePlayoutPrimed = false;
    }
    _liveQueue[seq] = _TimedAudioFrame(playAtLocalMs, frameType, pcmBytes);

    while (_liveQueue.length > 20) {
      _liveQueue.remove(_liveQueue.firstKey());
    }

    _ensureLivePlayoutLoop();
  }

  void _ensureLivePlayoutLoop() {
    if (_livePlayTimer != null) return;
    _livePlayTimer = Timer.periodic(const Duration(milliseconds: 8), (_) {
      if (_liveQueue.isEmpty) {
        _livePlayoutPrimed = false;
        return;
      }
      final now = _nowMs();

      while (_liveQueue.isNotEmpty &&
          now - _liveQueue.values.first.playAtLocalMs > 120) {
        _liveQueue.remove(_liveQueue.firstKey());
      }
      if (_liveQueue.isEmpty) return;

      if (!_livePlayoutPrimed) {
        if (_liveQueue.length < 2 && _liveQueue.values.first.playAtLocalMs > now + 10) {
          return;
        }
        if (_liveQueue.values.first.playAtLocalMs > now + 35) return;
        _livePlayoutPrimed = true;
      }

      int pushed = 0;
      while (_liveQueue.isNotEmpty &&
          pushed < 3 &&
          _liveQueue.values.first.playAtLocalMs <= now + 35) {
        final frame = _liveQueue.remove(_liveQueue.firstKey())!;
        final driftMs = now - frame.playAtLocalMs;
        int trimSamples = 0;
        if (driftMs > 30) {
          trimSamples = 44;
        } else if (driftMs < -30) {
          trimSamples = -44;
        }
        _playIncomingPcm16(
          frame.pcm,
          isVoice: frame.frameType == HostEngine.frameTypeMicVoice,
          adjustSamples: trimSamples,
        );
        pushed++;
      }
    });
  }

  void _flushAndStopLivePlayout() {
    _livePlayTimer?.cancel();
    _livePlayTimer = null;
    _liveQueue.clear();
    _livePlayoutPrimed = false;
    _releaseLiveAudioOut();
  }

  void _scheduleAcousticSyncClick(int playAtHostMs) {
    final localPlayMs = playAtHostMs - clockOffsetMs - effectiveLatencyOffsetMs;
    final delayMs = max<int>(0, localPlayMs - _nowMs());
    _ensureLiveAudioOutReady();

    Timer(Duration(milliseconds: delayMs), () {
      if (!isConnected) return;
      const sampleRate = 44100;
      const samples = 882;
      final beep = Float32List(samples);
      for (int i = 0; i < samples; i++) {
        final env = sin((pi * i) / samples);
        beep[i] = (sin(2 * pi * 1000 * i / sampleRate) * env * 0.78).toDouble();
      }
      _liveAudioOut.push(beep);
    });
  }

  Future<void> _handleEncryptedServerMessage(JsonMap data) async {
    switch (data['type']) {
      case 'KICKED':
      case 'HOST_SHUTTING_DOWN':
        _hostShutDown = true;
        lastError = (data['msg'] ?? 'Session ended by Host.').toString();
        await disconnect();
        notifyListeners();
        break;

      case 'SYNC_CLICK':
        final playAt = (data['playAtHostMs'] as num?)?.toInt();
        if (playAt != null) _scheduleAcousticSyncClick(playAt);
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
        currentTrackName = (data['trackName'] ?? 'Track').toString();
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
          if (isPlaying || isLiveBroadcastReceiving) await _forceStopAllLocal();
          return;
        }
        if (hbState == 'paused') {
          if (isPlaying || player.state.playing) await _forcePauseLocal();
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
          if (driftMs.abs() > 120) {
            await player.setRate(1.0);
            await player.seek(Duration(milliseconds: max<int>(0, expectedPosMs)));
          } else if (driftMs.abs() > 15) {
            await player.setRate(driftMs > 0 ? 1.015 : 0.985);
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
          currentTrackName = (data['label'] ?? 'Live System Audio').toString();
        } else {
          if ((data['label'] ?? '').toString().isNotEmpty) {
            currentTrackName = data['label'].toString();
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
        final allowed = data['allowed'] == true;
        if (allowed) {
          if (!_userRequestedMic) {
            _sendEncrypted({'type': 'MIC_STOP'});
            return;
          }
          micGranted = true;
          micRequested = false;
          await _startMicStream();
        } else {
          _userRequestedMic = false;
          micGranted = false;
          micRequested = false;
          await _stopMicStream();
        }
        notifyListeners();
        break;

      case 'VOICE_STATE':
        isSomeoneSpeaking = data['speaking'] == true;
        activeSpeakerName = data['speakerName']?.toString();
        _liveQueue.clear();
        _livePlayoutPrimed = false;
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

  Future<void> _executePlayAt(JsonMap data) async {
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

  void _scheduleWarmupSelfCheck(int startPosMs, int startAtHostMs) {
    Future.delayed(const Duration(milliseconds: 450), () async {
      if (!isPlaying || !isConnected || !mixer.autoSyncEnabled) return;
      final localHostNow = _nowMs() + clockOffsetMs;
      final expectedMs = startPosMs + (localHostNow - startAtHostMs) + effectiveLatencyOffsetMs;
      final actualMs = player.state.position.inMilliseconds;
      final startupError = expectedMs - actualMs;
      if (startupError.abs() > 30 && startupError.abs() < 220) {
        _learnedWarmupBiasMs = (_learnedWarmupBiasMs + (startupError ~/ 2)).clamp(-120, 150);
        await player.seek(Duration(milliseconds: max<int>(0, expectedMs)));
      }
    });
  }

  Future<void> _loadTrackSource({
    String? localPath,
    String? downloadUrl,
    required int version,
  }) async {
    isCachingTrack = true;
    notifyListeners();
    try {
      if (localPath != null && await File(localPath).exists()) {
        _cachedTrackFilePath = localPath;
        _cachedTrackVersion = version;
        await player.open(Media(localPath), play: false);
        await applyMixerSettings();
        _applyEffectiveVolume(pushHardware: false);
        return;
      }

      if (downloadUrl == null) return;
      if (!ChorusSecurity.isSafeLocalDownloadUrl(
        downloadUrl,
        allowLoopback: isLocalHostDevice,
      )) {
        AppLogger.warn('SEC', 'Blocked unsafe/non-LAN audio download URL');
        return;
      }

      final tempDir = await getTemporaryDirectory();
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
          // Prevent open-redirect SSRF from a rogue LAN relay
          req.followRedirects = false;
          final resp = await req.close().timeout(const Duration(seconds: 15));
          if (resp.statusCode == 200) {
            final sink = localFile.openWrite();
            await resp.pipe(sink);
          } else {
            AppLogger.warn('AUDIO', 'Track fetch declined with HTTP ${resp.statusCode}');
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
    } catch (e) {
      AppLogger.warn('AUDIO', 'Track cache fallback warning: $e');
      if (downloadUrl != null &&
          ChorusSecurity.isSafeLocalDownloadUrl(
            downloadUrl,
            allowLoopback: isLocalHostDevice,
          )) {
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
      if (ChorusSecurity.isValidPrivateLanIp(wifiIp)) return wifiIp;
    } catch (_) {}
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (ChorusSecurity.isValidPrivateLanIp(addr.address)) {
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
      if (ip == null || _httpAuthToken.isEmpty) return;
      _localRelayServer = await shelf_io.serve(
        (Request req) async {
          if (req.url.path != 'relay') {
            return Response.notFound('Not Found', headers: _securityHeaders);
          }
          if (req.method != 'GET' && req.method != 'HEAD') {
            return Response(405, body: 'Method Not Allowed', headers: _securityHeaders);
          }
          final provided = req.url.queryParameters['token'] ?? '';
          final valid = provided.isNotEmpty &&
              ChorusSecurity.constantTimeEquals(
                utf8.encode(provided),
                utf8.encode(_httpAuthToken),
              );
          if (!valid) {
            return Response.forbidden('Unauthorized', headers: _securityHeaders);
          }
          final f = File(filePath);
          if (!await f.exists()) {
            return Response.notFound('Missing', headers: _securityHeaders);
          }
          return Response.ok(
            req.method == 'HEAD' ? null : f.openRead(),
            headers: {
              ..._securityHeaders,
              'Content-Type': 'audio/mpeg',
              'Content-Length': '${await f.length()}',
            },
          );
        },
        InternetAddress.anyIPv4,
        0,
      );
      isServingAsRelay = true;
      _sendEncrypted({
        'type': 'RELAY_READY',
        'relayUrl': 'http://$ip:${_localRelayServer!.port}/relay?token=$_httpAuthToken',
      });
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _stopLocalRelayServer() async {
    try {
      await _localRelayServer?.close(force: true).timeout(const Duration(seconds: 2));
    } catch (_) {}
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

  double _computeBaseRoomGain() {
    if (hostGlobalMuted || hostPeerMuted) return 0.0;
    double base = userVolume * hostMasterVolume * hostPeerVolume;
    if (prefs.safeVolumeGuard) base = min<double>(base, 0.85);
    return base.clamp(0.0, 1.0);
  }

  void _applyEffectiveVolume({required bool pushHardware}) {
    final double baseTarget = _computeBaseRoomGain();
    if (pushHardware && isConnected && syncHardwareVolume) {
      if ((baseTarget - _lastSyncedHwVol).abs() >= 0.02 || baseTarget == 0.0) {
        _lastSyncedHwVol = baseTarget;
        NativeBridge.setSystemVolume(baseTarget);
      }
      player.setVolume(baseTarget <= 0.001 ? 0.0 : (isSomeoneSpeaking ? 18.0 : 100.0));
    } else {
      final double musicGain = isSomeoneSpeaking ? (baseTarget * 0.18) : baseTarget;
      player.setVolume(musicGain * 100.0);
    }
  }

  void requestMic() {
    if (!isConnected) return;
    _userRequestedMic = true;
    micRequested = true;
    _sendEncrypted({'type': 'MIC_REQUEST'});
    notifyListeners();
  }

  Future<void> releaseMic() async {
    _userRequestedMic = false;
    await _stopMicStream();
    micGranted = false;
    micRequested = false;
    _sendEncrypted({'type': 'MIC_STOP'});
    notifyListeners();
  }

  Future<void> _startMicStream() async {
    try {
      final allowed = await _micRecorder.hasPermission();
      if (!allowed) {
        lastError = 'Microphone permission is not granted. Allow Microphone permission and try again.';
        await releaseMic();
        return;
      }

      await _stopMicStream();

      Stream<Uint8List> stream;
      try {
        stream = await _micRecorder.startStream(
          const RecordConfig(
            encoder: AudioEncoder.pcm16bits,
            sampleRate: 44100,
            numChannels: 1,
            echoCancel: false,
            noiseSuppress: false,
            autoGain: true,
          ),
        );
      } catch (_) {
        stream = await _micRecorder.startStream(
          const RecordConfig(
            encoder: AudioEncoder.pcm16bits,
            sampleRate: 44100,
            numChannels: 1,
          ),
        );
      }

      AppLogger.info('MIC', 'Live encrypted microphone streaming started');
      _micSub = stream.listen(
        (Uint8List chunk) {
          final key = _sessionKey;
          if (!isConnected || !micGranted || !_userRequestedMic || key == null) return;
          if (_queuedMicChunks >= 4) return;

          _queuedMicChunks++;
          _micEncryptChain = _micEncryptChain.then((_) async {
            try {
              if (!isConnected || !micGranted || !_userRequestedMic) return;
              final sealed = await ChorusSecurity.encryptAudioPacket(
                plainFrame: chunk,
                sessionKey: key,
                roomRoutingTag: _roomRoutingTag,
              );
              _channel?.sink.add(sealed);
            } catch (_) {
            } finally {
              _queuedMicChunks = max<int>(0, _queuedMicChunks - 1);
            }
          });
        },
        onError: (Object err) {
          AppLogger.error('MIC', 'Mic stream runtime error', err);
          releaseMic();
        },
      );
    } catch (e) {
      AppLogger.error('MIC', 'Failed starting mic stream', e);
      lastError = 'Could not start microphone. Check OS Microphone privacy settings.';
      await releaseMic();
    }
  }

  Future<void> _stopMicStream() async {
    await _micSub?.cancel();
    _micSub = null;
    try {
      if (await _micRecorder.isRecording().timeout(const Duration(seconds: 1))) {
        await _micRecorder.stop().timeout(const Duration(seconds: 2));
      }
    } catch (_) {}
  }

  void _playIncomingPcm16(Uint8List bytes, {bool isVoice = false, int adjustSamples = 0}) {
    final baseGain = _computeBaseRoomGain();
    if (baseGain <= 0.001) return;
    final byteData = ByteData.sublistView(bytes);
    final rawCount = bytes.length ~/ 2;
    if (rawCount <= 0) return;

    final outCount = max<int>(64, rawCount - adjustSamples);
    final floats = Float32List(outCount);

    final double softwareGain = syncHardwareVolume
        ? (isVoice ? 1.35 : 0.94)
        : (isVoice ? min<double>(1.35, baseGain * 1.35) : baseGain);

    for (int i = 0; i < outCount; i++) {
      final srcIdx = i < rawCount ? i : (rawCount - 1);
      final raw = (byteData.getInt16(srcIdx * 2, Endian.little) / 32768.0) * softwareGain;
      floats[i] = raw.clamp(-0.95, 0.95);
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

  Future<void> _sendEncrypted(JsonMap payload) async {
    final key = _sessionKey;
    final ws = _channel;
    if (key == null || ws == null || _connectedRoomId.isEmpty) return;
    try {
      final sealed = await ChorusSecurity.encryptControlMessage(payload, key, _connectedRoomId);
      ws.sink.add(sealed);
    } catch (_) {}
  }

  void _sendPing() => _sendEncrypted({'type': 'PING', 'clientSendMs': _nowMs()});
  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  Future<void> _closeTransportOnly() async {
    _clockPingTimer?.cancel();
    _watchdogTimer?.cancel();
    _scheduledPlayTimer?.cancel();
    _flushAndStopLivePlayout();
    _pendingPlayAt = null;
    _userRequestedMic = false;
    await _stopMicStream();
    await _stopLocalRelayServer();
    try {
      _liveAudioUdpListener?.close();
    } catch (_) {}
    _liveAudioUdpListener = null;
    try {
      await player.stop().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _channel?.sink.close().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _channel = null;
    _sessionKey = null;
    _ephemeralKeyPair = null;
    _controlReplayGuard.clear();
    _audioReplayGuard.clear();
    isConnected = false;
    isPlaying = false;
    isLiveBroadcastReceiving = false;
    micGranted = false;
    micRequested = false;
  }

  Future<void> disconnect() async {
    _connGen++;
    _intentionalDisconnect = true;
    _reconnectTimer?.cancel();
    isReconnecting = false;
    isPendingApproval = false;
    statusNotice = null;
    _reconnectToken = null;
    _httpAuthToken = '';
    final wasHostSelf = isLocalHostDevice;
    await _closeTransportOnly();
    if (!wasHostSelf) await NativeBridge.releaseHotspotClientWifi();
    isLocalHostDevice = false;
    hostMasterVolume = 0.72;
    hostGlobalMuted = false;
    hostPeerVolume = 1.0;
    hostPeerMuted = false;
    hostTrimMs = 0;
    _lastSyncedHwVol = -1.0;
    trackPosition = Duration.zero;
    trackDuration = Duration.zero;
    try {
      await WakelockPlus.disable();
    } catch (_) {}
    notifyListeners();
  }

  @override
  void dispose() {
    prefs.removeListener(_onPrefsChanged);
    _audioDeviceSub?.cancel();
    _nativeOutputSub?.cancel();
    _networkEventSub?.cancel();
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

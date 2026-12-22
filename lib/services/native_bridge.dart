import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';

typedef HotspotMap = Map<String, String>;

class NativeAudioOutputInfo {
  final String name;
  final String type; // bluetooth, wearable, theater, wired, builtin
  final int latencyMs;

  const NativeAudioOutputInfo({
    required this.name,
    required this.type,
    required this.latencyMs,
  });

  factory NativeAudioOutputInfo.fromMap(Map<dynamic, dynamic> map) {
    return NativeAudioOutputInfo(
      name: (map['name'] ?? 'Speaker').toString(),
      type: (map['type'] ?? 'builtin').toString(),
      latencyMs: (map['latencyMs'] as num?)?.toInt() ?? 0,
    );
  }
}

class NativeBridge {
  static const MethodChannel _androidMethod =
      MethodChannel('com.netizenherelab.chorushere/native');
  static const EventChannel _androidAudioEvents =
      EventChannel('com.netizenherelab.chorushere/system_audio');
  static const MethodChannel _windowsAudioMethod =
      MethodChannel('com.netizenherelab.chorushere/windows_audio');

  static final StreamController<Uint8List> _systemAudioController =
      StreamController<Uint8List>.broadcast();
  static final StreamController<String> _deepLinkController =
      StreamController<String>.broadcast();
  static final StreamController<NativeAudioOutputInfo> _audioOutputController =
      StreamController<NativeAudioOutputInfo>.broadcast();

  static StreamSubscription<dynamic>? _androidAudioSub;
  static bool _initialized = false;

  static Stream<Uint8List> get systemAudioStream => _systemAudioController.stream;
  static Stream<String> get deepLinkStream => _deepLinkController.stream;
  static Stream<NativeAudioOutputInfo> get audioOutputStream =>
      _audioOutputController.stream;

  static void init() {
    if (_initialized) return;
    _initialized = true;

    if (Platform.isWindows) {
      _windowsAudioMethod.setMethodCallHandler((call) async {
        if (call.method == 'onAudioChunk' && call.arguments is Uint8List) {
          _systemAudioController.add(call.arguments as Uint8List);
        }
      });
    } else if (Platform.isAndroid) {
      _androidMethod.setMethodCallHandler((call) async {
        if (call.method == 'onDeepLink' && call.arguments is String) {
          _deepLinkController.add(call.arguments as String);
        } else if (call.method == 'onAudioOutputChanged' && call.arguments is Map) {
          _audioOutputController.add(
            NativeAudioOutputInfo.fromMap(call.arguments as Map<dynamic, dynamic>),
          );
        }
      });
    }
  }

  static Future<String?> getInitialDeepLink() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _androidMethod.invokeMethod<String>('getInitialDeepLink');
    } catch (_) {
      return null;
    }
  }

  static Future<String?> scanQrOffline() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _androidMethod.invokeMethod<String>('scanQrOffline');
    } catch (_) {
      return null;
    }
  }

  static Future<bool> bindWifiNetwork() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _androidMethod.invokeMethod<bool>('bindWifiNetwork') == true;
    } catch (_) {
      return false;
    }
  }

  static Future<HotspotMap?> startLocalHotspot() async {
    if (!Platform.isAndroid) return null;
    try {
      final dynamic res = await _androidMethod.invokeMethod<dynamic>('startLocalHotspot');
      if (res is! Map) return null;
      return {
        'ssid': (res['ssid'] ?? '').toString(),
        'pass': (res['pass'] ?? '').toString(),
      };
    } catch (_) {
      return null;
    }
  }

  static Future<void> stopLocalHotspot() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidMethod.invokeMethod<void>('stopLocalHotspot');
    } catch (_) {}
  }

  static Future<bool> connectToWifi(String ssid, String pass) async {
    if (!Platform.isAndroid || ssid.isEmpty) return false;
    try {
      return await _androidMethod.invokeMethod<bool>(
            'connectToWifi',
            {'ssid': ssid, 'pass': pass},
          ) ==
          true;
    } catch (_) {
      return false;
    }
  }

  static Future<NativeAudioOutputInfo?> getCurrentAudioOutput() async {
    if (!Platform.isAndroid) return null;
    try {
      final dynamic res = await _androidMethod.invokeMethod<dynamic>('getCurrentAudioOutput');
      if (res is! Map) return null;
      return NativeAudioOutputInfo.fromMap(res);
    } catch (_) {
      return null;
    }
  }

  /// Synchronizes real OS hardware media volume across Android phones & Windows laptops.
  static Future<void> setSystemVolume(double normalized) async {
    final double clamped = normalized.clamp(0.0, 1.0);
    try {
      if (Platform.isAndroid) {
        await _androidMethod.invokeMethod<void>('setSystemVolume', {'level': clamped});
      } else if (Platform.isWindows) {
        await _windowsAudioMethod.invokeMethod<void>('setSystemVolume', clamped);
      }
    } catch (_) {}
  }

  static Future<bool> startSystemAudioCapture() async {
    init();
    try {
      if (Platform.isWindows) {
        return await _windowsAudioMethod.invokeMethod<bool>('startSystemAudio') == true;
      } else if (Platform.isAndroid) {
        _androidAudioSub ??= _androidAudioEvents.receiveBroadcastStream().listen(
          (event) {
            if (event is Uint8List) _systemAudioController.add(event);
          },
        );
        return await _androidMethod.invokeMethod<bool>('startSystemAudio') == true;
      }
    } catch (_) {}
    return false;
  }

  static Future<void> stopSystemAudioCapture() async {
    try {
      if (Platform.isWindows) {
        await _windowsAudioMethod.invokeMethod<void>('stopSystemAudio');
      } else if (Platform.isAndroid) {
        await _androidMethod.invokeMethod<void>('stopSystemAudio');
        await _androidAudioSub?.cancel();
        _androidAudioSub = null;
      }
    } catch (_) {}
  }
}

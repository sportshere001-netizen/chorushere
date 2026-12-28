import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';

class HotspotStartResult {
  final bool ok;
  final String ssid;
  final String pass;
  final String apIp;
  final bool needsLocationService;
  final bool needsWifiOn;
  final String? error;

  const HotspotStartResult({
    required this.ok,
    this.ssid = '',
    this.pass = '',
    this.apIp = '',
    this.needsLocationService = false,
    this.needsWifiOn = false,
    this.error,
  });
}

class WifiConnectResult {
  final bool ok;
  final String? error;

  const WifiConnectResult({required this.ok, this.error});
}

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
  static final StreamController<String> _networkEventController =
      StreamController<String>.broadcast();

  static StreamSubscription<dynamic>? _androidAudioSub;
  static bool _initialized = false;

  static Stream<Uint8List> get systemAudioStream => _systemAudioController.stream;
  static Stream<String> get deepLinkStream => _deepLinkController.stream;
  static Stream<NativeAudioOutputInfo> get audioOutputStream =>
      _audioOutputController.stream;
  static Stream<String> get networkEventStream => _networkEventController.stream;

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
        } else if (call.method == 'onNetworkChanged' && call.arguments is String) {
          _networkEventController.add(call.arguments as String);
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
      return await _androidMethod
              .invokeMethod<bool>('bindWifiNetwork')
              .timeout(const Duration(seconds: 2)) ==
          true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> unbindWifiNetwork() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidMethod
          .invokeMethod<void>('unbindWifiNetwork')
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  static Future<void> releaseHotspotClientWifi() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidMethod
          .invokeMethod<void>('releaseHotspotClientWifi')
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  static Future<String> getHotspotApIp() async {
    if (!Platform.isAndroid) return '';
    try {
      return await _androidMethod
              .invokeMethod<String>('getHotspotApIp')
              .timeout(const Duration(seconds: 2)) ??
          '';
    } catch (_) {
      return '';
    }
  }

  static Future<HotspotStartResult> startLocalHotspotDetailed() async {
    if (!Platform.isAndroid) {
      return const HotspotStartResult(
        ok: false,
        error: 'Windows uses its built-in Mobile Hotspot toggle. Tap "Open Windows Mobile Hotspot Settings".',
      );
    }
    try {
      final dynamic res = await _androidMethod
          .invokeMethod<dynamic>('startLocalHotspot')
          .timeout(const Duration(seconds: 10));
      if (res is Map) {
        return HotspotStartResult(
          ok: res['ok'] == true,
          ssid: (res['ssid'] ?? '').toString(),
          pass: (res['pass'] ?? '').toString(),
          apIp: (res['apIp'] ?? '').toString(),
          needsLocationService: res['needsLocationService'] == true,
          needsWifiOn: res['needsWifiOn'] == true,
          error: res['error']?.toString(),
        );
      }
      return const HotspotStartResult(
        ok: false,
        error: 'Could not start in-app hotspot. Tap "Open Phone Hotspot Settings" instead.',
      );
    } catch (e) {
      return HotspotStartResult(
        ok: false,
        error: 'Hotspot timed out or blocked by OS ($e). Tap "Open Phone Hotspot Settings" instead.',
      );
    }
  }

  static Future<void> stopLocalHotspot() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidMethod.invokeMethod<void>('stopLocalHotspot');
    } catch (_) {}
  }

  static Future<void> openHotspotSettings() async {
    try {
      if (Platform.isAndroid) {
        await _androidMethod.invokeMethod<void>('openHotspotSettings');
      } else if (Platform.isWindows) {
        await Process.run('cmd', ['/c', 'start', 'ms-settings:network-mobilehotspot']);
      }
    } catch (_) {}
  }

  static Future<void> openLocationSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _androidMethod.invokeMethod<void>('openLocationSettings');
    } catch (_) {}
  }

  static Future<WifiConnectResult> connectToWifiDetailed(String ssid, String pass) async {
    if (!Platform.isAndroid || ssid.isEmpty) {
      return const WifiConnectResult(ok: false, error: 'Invalid Wi-Fi SSID.');
    }
    try {
      final dynamic res = await _androidMethod
          .invokeMethod<dynamic>('connectToWifi', {'ssid': ssid, 'pass': pass})
          .timeout(const Duration(seconds: 28));
      if (res is Map) {
        return WifiConnectResult(
          ok: res['ok'] == true,
          error: res['error']?.toString(),
        );
      }
      return WifiConnectResult(ok: res == true);
    } catch (e) {
      return WifiConnectResult(ok: false, error: 'Wi-Fi join timed out ($e).');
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

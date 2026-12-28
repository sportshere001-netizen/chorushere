import 'dart:convert';

class PlaylistTrack {
  final String path;
  final String name;

  PlaylistTrack({required this.path, required this.name});
}

enum StereoMode { stereo, leftOnly, rightOnly }

class PendingJoinRequest {
  final String id;
  final String name;
  final String platform;
  final String remoteIp;
  final String outputName;
  final DateTime requestedAt;

  PendingJoinRequest({
    required this.id,
    required this.name,
    required this.platform,
    required this.remoteIp,
    required this.outputName,
    required this.requestedAt,
  });
}

class ConnectedPeer {
  final String id;
  final String name;
  final String platform;
  final String remoteIp;
  int batteryLevel;
  bool isCharging;
  bool canRelay;
  String? relayUrl;
  int relayLoad;
  bool micRequested;
  bool micAllowed;

  String outputName;
  String outputType;
  int hardwareLatencyMs;
  int hostTrimMs;
  double hostVolume;
  bool hostMuted;
  StereoMode hostStereoMode;

  ConnectedPeer({
    required this.id,
    required this.name,
    required this.platform,
    this.remoteIp = '',
    this.batteryLevel = 100,
    this.isCharging = false,
    this.canRelay = false,
    this.relayUrl,
    this.relayLoad = 0,
    this.micRequested = false,
    this.micAllowed = false,
    this.outputName = 'Built-in Speaker',
    this.outputType = 'builtin',
    this.hardwareLatencyMs = 0,
    this.hostTrimMs = 0,
    this.hostVolume = 1.0,
    this.hostMuted = false,
    this.hostStereoMode = StereoMode.stereo,
  });

  int get totalLatencyMs => hardwareLatencyMs + hostTrimMs;

  int get healthScore {
    int score = batteryLevel;
    if (isCharging) score += 40;
    if (platform == 'WINDOWS' || platform == 'MACOS' || platform == 'LINUX') {
      score += 50;
    }
    if (!canRelay) score -= 200;
    return score - (relayLoad * 15);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'remoteIp': remoteIp,
        'batteryLevel': batteryLevel,
        'isCharging': isCharging,
        'canRelay': canRelay,
        'relayUrl': relayUrl,
        'relayLoad': relayLoad,
        'micRequested': micRequested,
        'micAllowed': micAllowed,
        'outputName': outputName,
        'outputType': outputType,
        'hardwareLatencyMs': hardwareLatencyMs,
        'hostTrimMs': hostTrimMs,
        'hostVolume': hostVolume,
        'hostMuted': hostMuted,
        'hostStereoMode': hostStereoMode.index,
      };

  factory ConnectedPeer.fromJson(Map<String, dynamic> json) => ConnectedPeer(
        id: json['id'] ?? '',
        name: json['name'] ?? 'Speaker',
        platform: json['platform'] ?? 'DEVICE',
        remoteIp: json['remoteIp'] ?? '',
        batteryLevel: json['batteryLevel'] ?? 100,
        isCharging: json['isCharging'] ?? false,
        canRelay: json['canRelay'] ?? false,
        relayUrl: json['relayUrl'],
        relayLoad: json['relayLoad'] ?? 0,
        micRequested: json['micRequested'] ?? false,
        micAllowed: json['micAllowed'] ?? false,
        outputName: json['outputName'] ?? 'Built-in Speaker',
        outputType: json['outputType'] ?? 'builtin',
        hardwareLatencyMs: json['hardwareLatencyMs'] ?? 0,
        hostTrimMs: json['hostTrimMs'] ?? 0,
        hostVolume: (json['hostVolume'] as num?)?.toDouble() ?? 1.0,
        hostMuted: json['hostMuted'] ?? false,
        hostStereoMode:
            StereoMode.values[((json['hostStereoMode'] as int?) ?? 0).clamp(0, 2)],
      );
}

/// Zero-secret UDP discovery record (never carries PIN, QR secret, or Wi-Fi password).
class DiscoveredRoom {
  final String hostId;
  final String roomId;
  final String hostName;
  final String ip;
  final int port;
  final int peerCount;
  final int maxPeers;
  final bool requireApproval;
  final DateTime lastSeen;

  DiscoveredRoom({
    required this.hostId,
    required this.roomId,
    required this.hostName,
    required this.ip,
    required this.port,
    required this.peerCount,
    this.maxPeers = 100,
    this.requireApproval = true,
    required this.lastSeen,
  });
}

/// High-entropy QR payload displayed physically on the Host screen only.
class QrRoomPayload {
  final String roomId;
  final String hostName;
  final String ip;
  final int port;
  final String secret;
  final String? wifiSsid;
  final String? wifiPass;

  QrRoomPayload({
    required this.roomId,
    required this.hostName,
    required this.ip,
    required this.port,
    required this.secret,
    this.wifiSsid,
    this.wifiPass,
  });

  String encode() {
    final params = <String, String>{
      'v': '2',
      'rid': roomId,
      'ip': ip,
      'port': '$port',
      'sec': secret,
      'host': hostName,
    };
    if (wifiSsid != null && wifiSsid!.isNotEmpty) {
      params['ssid'] = wifiSsid!;
      if (wifiPass != null && wifiPass!.isNotEmpty) {
        params['pass'] = wifiPass!;
      }
    }
    return Uri(scheme: 'chorushere', host: 'join', queryParameters: params).toString();
  }

  static QrRoomPayload? decode(String raw) {
    final trimmed = raw.trim();
    if (trimmed.toLowerCase().startsWith('chorushere://')) {
      try {
        final uri = Uri.parse(trimmed);
        final ip = uri.queryParameters['ip'];
        final sec = uri.queryParameters['sec'];
        final rid = uri.queryParameters['rid'] ?? '';
        final port = int.tryParse(uri.queryParameters['port'] ?? '8765') ?? 8765;
        final host = uri.queryParameters['host'] ?? 'Room';
        if (ip != null && ip.isNotEmpty && sec != null && sec.length >= 16) {
          return QrRoomPayload(
            roomId: rid,
            hostName: host,
            ip: ip,
            port: port,
            secret: sec,
            wifiSsid: uri.queryParameters['ssid'],
            wifiPass: uri.queryParameters['pass'],
          );
        }
      } catch (_) {}
    }

    try {
      final map = jsonDecode(trimmed) as Map<String, dynamic>;
      if (map['app'] != 'ChorusHere') return null;
      final sec = (map['sec'] ?? '').toString();
      if (sec.length < 16) return null;
      return QrRoomPayload(
        roomId: (map['rid'] ?? '').toString(),
        hostName: (map['host'] ?? 'Room').toString(),
        ip: map['ip'] as String,
        port: map['port'] as int,
        secret: sec,
        wifiSsid: map['ssid'] as String?,
        wifiPass: map['pass'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

class MixerSettings {
  String presetName;
  double bassDb;
  double midDb;
  double trebleDb;
  bool clarityEnhancer;
  StereoMode stereoMode;
  bool autoSyncEnabled;
  String detectedOutputLabel;
  String outputName;
  String outputType;
  int btOffsetMs;

  MixerSettings({
    this.presetName = 'Balanced',
    this.bassDb = 0,
    this.midDb = 0,
    this.trebleDb = 0,
    this.clarityEnhancer = false,
    this.stereoMode = StereoMode.stereo,
    this.autoSyncEnabled = true,
    this.detectedOutputLabel = 'Built-in Speaker (Auto 0 ms)',
    this.outputName = 'Built-in Speaker',
    this.outputType = 'builtin',
    this.btOffsetMs = 0,
  });

  String buildMpvFilterChain() {
    final filters = <String>[];

    if (bassDb.abs() > 0.2 || midDb.abs() > 0.2 || trebleDb.abs() > 0.2) {
      filters.add(
        'lavfi=[equalizer=f=100:t=q:w=1.2:g=${bassDb.toStringAsFixed(1)},'
        'equalizer=f=1000:t=q:w=1.0:g=${midDb.toStringAsFixed(1)},'
        'equalizer=f=7500:t=q:w=1.2:g=${trebleDb.toStringAsFixed(1)}]',
      );
    }

    if (clarityEnhancer) {
      filters.add('lavfi=[acompressor=threshold=-18dB:ratio=2.8:attack=15:release=220]');
    }

    if (stereoMode == StereoMode.leftOnly) {
      filters.add('lavfi=[pan=stereo|c0=c0|c1=c0]');
    } else if (stereoMode == StereoMode.rightOnly) {
      filters.add('lavfi=[pan=stereo|c0=c1|c1=c1]');
    }

    return filters.join(',');
  }
}

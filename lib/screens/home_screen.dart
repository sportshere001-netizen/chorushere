import 'dart:async';
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../models/chorus_models.dart';
import '../services/client_engine.dart';
import '../services/host_engine.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../widgets/consent_widgets.dart';

class HomeScreen extends StatefulWidget {
  final HostEngine host;
  final ClientEngine client;
  final PreferencesService prefs;

  const HomeScreen({
    super.key,
    required this.host,
    required this.client,
    required this.prefs,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool isHostTab = false;
  bool showManualEntry = false;
  bool _isAddingSongs = false;
  bool _isPairingWifi = false;
  late final TextEditingController _roomCtrl;
  final TextEditingController _ipCtrl = TextEditingController();
  final TextEditingController _pinCtrl = TextEditingController();
  StreamSubscription<String>? _deepLinkSub;

  @override
  void initState() {
    super.initState();
    _roomCtrl = TextEditingController(text: '${widget.prefs.deviceName} Room');
    widget.client.onHostTrackFinished = () {
      if (widget.host.isRunning && widget.host.playlist.length > 1) {
        widget.host.nextTrack(autoPlay: true);
      }
    };
    _initDeepLinks();
  }

  Future<void> _initDeepLinks() async {
    NativeBridge.init();
    final initial = await NativeBridge.getInitialDeepLink();
    if (initial != null) _handleQrPayload(initial);
    _deepLinkSub = NativeBridge.deepLinkStream.listen(_handleQrPayload);
  }

  Future<void> _handleQrPayload(String raw) async {
    final payload = QrRoomPayload.decode(raw);
    if (payload == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('That QR code is not a valid ChorusHere room.')),
        );
      }
      return;
    }

    setState(() => isHostTab = false);
    int handshakeRetries = 2;

    if (Platform.isAndroid &&
        payload.wifiSsid != null &&
        payload.wifiSsid!.isNotEmpty &&
        mounted) {
      final allowWifi = await TransparentPermissionHelper.requestWithExplanation(
        context: context,
        consentKey: 'auto_join_wifi_${payload.wifiSsid}',
        icon: Icons.wifi_lock_rounded,
        title: 'Connect to Room Hotspot Wi-Fi',
        whatWeNeed: 'Join "${payload.wifiSsid}" and pin local offline routing.',
        whyWeNeedIt:
            'Connects directly to the Host hotspot without manual Wi-Fi settings. Tap "Connect" when Android asks.',
        whereDataGoes: 'Direct local Wi-Fi link to the Host only. No internet traffic.',
      );
      if (allowWifi) {
        setState(() => _isPairingWifi = true);
        final wifiRes = await NativeBridge.connectToWifiDetailed(
          payload.wifiSsid!,
          payload.wifiPass ?? '',
        );
        if (mounted) setState(() => _isPairingWifi = false);
        if (!wifiRes.ok) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                duration: const Duration(seconds: 7),
                content: Text(
                  wifiRes.error ?? 'Join Wi-Fi "${payload.wifiSsid}" manually, then scan QR again.',
                ),
              ),
            );
          }
          return;
        }
        await Future.delayed(const Duration(milliseconds: 1200));
        handshakeRetries = 5;
      }
    }

    await widget.client.connect(
      ip: payload.ip,
      port: payload.port,
      credential: payload.secret,
      authMode: 'qr',
      maxRetries: handshakeRetries,
    );
  }

  @override
  void dispose() {
    _deepLinkSub?.cancel();
    _roomCtrl.dispose();
    _ipCtrl.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _startHostRoom({bool createOfflineHotspot = false}) async {
    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: createOfflineHotspot ? 'offline_hotspot_host' : 'local_network_host',
      icon: createOfflineHotspot ? Icons.wifi_tethering_rounded : Icons.podcasts_rounded,
      title: createOfflineHotspot
          ? 'Create Local Room Hotspot'
          : 'Start Encrypted Room on Wi-Fi',
      whatWeNeed: createOfflineHotspot
          ? 'Android Location, Nearby Wi-Fi Devices, and Local Hotspot permissions.'
          : 'Local Wi-Fi hosting, Bluetooth output detection, and Volume Sync permissions.',
      whyWeNeedIt:
          'Allows nearby phones and PCs to connect over an encrypted local network with no cloud servers.',
      whereDataGoes: 'Private local network only. Zero internet or external servers.',
      osPermission: Platform.isAndroid
          ? (createOfflineHotspot ? Permission.locationWhenInUse : Permission.nearbyWifiDevices)
          : null,
    );
    if (!ok) return;

    if (Platform.isAndroid) {
      await [
        Permission.nearbyWifiDevices,
        Permission.bluetoothConnect,
        if (createOfflineHotspot) Permission.locationWhenInUse,
      ].request();
    }

    final started = createOfflineHotspot
        ? await widget.host.startOfflineHotspotAndRoom(_roomCtrl.text)
        : await widget.host.startRoom(_roomCtrl.text);
    if (!started) return;

    widget.host.hostSelfPeerId = widget.client.deviceId;
    await widget.client.connect(
      ip: '127.0.0.1',
      port: HostEngine.wsHttpPort,
      credential: widget.host.qrSecret,
      authMode: 'qr',
      isHostSelf: true,
      maxRetries: 3,
    );
  }

  Future<void> _openHotspotSettingsHelper() async {
    await NativeBridge.openHotspotSettings();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 6),
        content: Text(
          Platform.isWindows
              ? 'Turn ON Windows Mobile Hotspot, connect phones to it, then tap "Start Room on Current Wi-Fi".'
              : 'Turn ON Mobile Hotspot, connect other devices to it, then return and tap "Start Room on Current Wi-Fi".',
        ),
      ),
    );
  }

  Future<void> _promptPinForRoom(DiscoveredRoom room) async {
    final pinInputCtrl = TextEditingController();
    final enteredPin = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Text(
          'Join "${room.hostName}"',
          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Enter the 6-digit Room PIN shown on the Host screen:',
              style: TextStyle(fontSize: 14, height: 1.35),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: pinInputCtrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              textAlign: TextAlign.center,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w900, letterSpacing: 6),
              decoration: const InputDecoration(hintText: '000000', counterText: ''),
              onSubmitted: (v) {
                if (v.trim().length == 6) Navigator.pop(ctx, v.trim());
              },
            ),
            if (Platform.isAndroid) ...[
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(ctx);
                  _scanQrToJoin();
                },
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                label: const Text('Or Scan QR Code Instead (No Typing)'),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () {
              final val = pinInputCtrl.text.trim();
              if (val.length == 6) Navigator.pop(ctx, val);
            },
            child: const Text('Join Room'),
          ),
        ],
      ),
    );
    pinInputCtrl.dispose();

    if (enteredPin != null && enteredPin.length == 6) {
      await widget.client.connect(
        ip: room.ip,
        port: room.port,
        credential: enteredPin,
        authMode: 'pin',
        maxRetries: 3,
      );
    }
  }

  Future<void> _pickMultipleSongs() async {
    if (_isAddingSongs) return;
    setState(() => _isAddingSongs = true);
    try {
      const audioGroup = XTypeGroup(
        label: 'Audio Files',
        extensions: ['mp3', 'wav', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wma'],
        mimeTypes: ['audio/*'],
        uniformTypeIdentifiers: ['public.audio'],
      );
      final files = await openFiles(acceptedTypeGroups: [audioGroup]);
      if (files.isEmpty) return;

      final tempDir = await getTemporaryDirectory();
      final picked = <PlaylistTrack>[];

      for (final f in files) {
        try {
          final fileName = f.name.isNotEmpty
              ? f.name
              : f.path.split(Platform.pathSeparator).last;
          String usablePath = f.path;

          if (usablePath.isEmpty ||
              usablePath.startsWith('content://') ||
              !await File(usablePath).exists()) {
            final safeName = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
            final copyPath =
                '${tempDir.path}/picked_${DateTime.now().microsecondsSinceEpoch}_$safeName';
            final sink = File(copyPath).openWrite();
            try {
              await sink.addStream(f.openRead());
              await sink.flush();
            } finally {
              await sink.close();
            }
            usablePath = copyPath;
          }
          picked.add(PlaylistTrack(path: usablePath, name: fileName));
        } catch (_) {}
      }

      if (picked.isNotEmpty) await widget.host.addTracksToPlaylist(picked);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not import some audio files: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isAddingSongs = false);
    }
  }

  Future<void> _toggleLiveSystemBroadcast() async {
    if (widget.host.isLiveSystemBroadcast) {
      await widget.host.stopLiveSystemBroadcast();
      return;
    }

    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: 'system_audio_broadcast',
      icon: Icons.cast_connected_rounded,
      title: 'Cast Supported Device Audio',
      whatWeNeed: Platform.isWindows
          ? 'Windows WASAPI System Audio Loopback access.'
          : 'Android MediaProjection Capture + Notification access.',
      whyWeNeedIt:
          'Streams supported app audio over encrypted local audio. Note: Android DRM-protected apps may block capture, and OS security cannot delay the Host\'s own speaker.',
      whereDataGoes: 'Encrypted locally over your Wi-Fi/Hotspot only. Never recorded or uploaded.',
      osPermission: Platform.isAndroid ? Permission.notification : null,
    );
    if (!ok) return;

    if (Platform.isAndroid) {
      final micOk = await Permission.microphone.request();
      if (!micOk.isGranted) return;
    }

    await widget.host.startLiveSystemBroadcast();
  }

  Future<void> _scanQrToJoin() async {
    if (!Platform.isAndroid) {
      setState(() => showManualEntry = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Tap a nearby room above or enter Host IP & 6-digit PIN.')),
      );
      return;
    }

    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: 'camera_qr_scan',
      icon: Icons.qr_code_scanner_rounded,
      title: 'Camera & Bluetooth Output Detection',
      whatWeNeed: 'Temporary rear camera access and Bluetooth audio device status.',
      whyWeNeedIt:
          'Scans the Host QR code offline and detects connected Bluetooth speakers for latency calibration.',
      whereDataGoes: 'No photos saved or uploaded. Stays strictly on your local network.',
      osPermission: Permission.camera,
    );
    if (!ok || !mounted) return;
    await Permission.bluetoothConnect.request();

    final raw = await NativeBridge.scanQrOffline();
    if (raw != null && raw.isNotEmpty) {
      await _handleQrPayload(raw);
    }
  }

  Future<void> _toggleLocalIntercomMic() async {
    if (widget.client.micGranted || widget.client.micRequested) {
      await widget.client.releaseMic();
      return;
    }

    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: 'intercom_mic_v2',
      icon: Icons.mic_rounded,
      title: 'Enable Live Room Microphone',
      whatWeNeed: 'Access to this device\'s microphone while you speak.',
      whyWeNeedIt:
          'Streams your voice live over encrypted local audio to connected speakers. Stops immediately when you tap Stop or disconnect.',
      whereDataGoes: 'Encrypted locally to room speakers only. Never recorded, saved, or uploaded.',
      osPermission: Platform.isAndroid ? Permission.microphone : null,
    );
    if (!ok) return;

    widget.client.requestMic();
  }

  String _formatDuration(Duration d) {
    final mins = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final secs = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  IconData _outputIcon(String type) {
    switch (type) {
      case 'bluetooth':
        return Icons.bluetooth_audio_rounded;
      case 'wearable':
        return Icons.watch_rounded;
      case 'theater':
        return Icons.tv_rounded;
      case 'wired':
        return Icons.headphones_rounded;
      default:
        return Icons.speaker_rounded;
    }
  }

  void _openQrInviteSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final host = widget.host;
          final cs = Theme.of(ctx).colorScheme;
          final qrData = QrRoomPayload(
            roomId: host.roomId,
            hostName: host.roomName,
            ip: host.localIp,
            port: HostEngine.wsHttpPort,
            secret: host.qrSecret,
            wifiSsid: host.hotspotSsid,
            wifiPass: host.hotspotPass,
          ).encode();

          return Padding(
            padding: const EdgeInsets.fromLTRB(24, 6, 24, 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(host.roomName, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                const SizedBox(height: 4),
                Text(
                  'Scan QR for instant encrypted join, or share the 6-digit PIN below',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.7)),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: cs.outline),
                  ),
                  child: QrImageView(data: qrData, size: 200),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Text(
                    '6-Digit PIN:  ${host.manualPin}',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 2.5,
                      color: cs.primary,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Host IP: ${host.localIp}  •  Room ID: ${host.roomId}',
                  style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.72)),
                ),
                if (host.hasOfflineHotspot) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Hotspot Wi-Fi: ${host.hotspotSsid}  (Pass: ${host.hotspotPass})',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.secondary),
                  ),
                ],
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Ask Host Before Admitting PIN Guests',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text(
                    'Recommended on shared Wi-Fi (QR guests still join immediately)',
                    style: TextStyle(fontSize: 12),
                  ),
                  value: host.requireHostApprovalForPin,
                  onChanged: (v) {
                    host.setRequireHostApproval(v);
                    setSheetState(() {});
                  },
                ),
                if (host.detectedLanIps.length > 1) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: host.detectedLanIps
                        .map(
                          (ip) => ChoiceChip(
                            label: Text(ip),
                            selected: host.localIp == ip,
                            onSelected: (_) {
                              host.selectLanIp(ip);
                              setSheetState(() {});
                            },
                          ),
                        )
                        .toList(),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  void _openPlaylistSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final host = widget.host;
          final cs = Theme.of(ctx).colorScheme;
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.58,
            maxChildSize: 0.85,
            builder: (_, scrollCtrl) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Playlist Queue (${host.playlist.length})',
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                      ),
                      FilledButton.icon(
                        onPressed: _isAddingSongs
                            ? null
                            : () async {
                                await _pickMultipleSongs();
                                if (ctx.mounted) setSheetState(() {});
                              },
                        icon: const Icon(Icons.playlist_add_rounded, size: 18),
                        label: Text(_isAddingSongs ? 'Adding...' : 'Add Songs'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: host.playlist.isEmpty
                        ? const Center(child: Text('No songs yet. Tap "Add Songs" to pick tracks.'))
                        : ListView.builder(
                            controller: scrollCtrl,
                            itemCount: host.playlist.length,
                            itemBuilder: (_, idx) {
                              final item = host.playlist[idx];
                              final active = idx == host.currentTrackIndex;
                              return ListTile(
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                tileColor: active ? cs.primary.withValues(alpha: 0.12) : null,
                                leading: Icon(
                                  active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                                  color: active ? cs.primary : null,
                                ),
                                title: Text(
                                  item.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontWeight: active ? FontWeight.w700 : FontWeight.w500),
                                ),
                                trailing: IconButton(
                                  icon: const Icon(Icons.close_rounded, size: 18),
                                  onPressed: () {
                                    host.removeTrackAt(idx);
                                    setSheetState(() {});
                                  },
                                ),
                                onTap: () {
                                  host.selectTrackIndex(idx, autoPlay: true);
                                  Navigator.pop(ctx);
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _openDeviceControlSheet(ConnectedPeer peer) {
    final host = widget.host;
    final isSelf = peer.id == host.hostSelfPeerId;

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final livePeer = host.peers[peer.id] ?? peer;
          final cs = Theme.of(ctx).colorScheme;
          return Padding(
            padding: const EdgeInsets.fromLTRB(22, 4, 22, 26),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(_outputIcon(livePeer.outputType), color: cs.primary, size: 28),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${livePeer.name}${isSelf ? " (Host)" : ""}',
                            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                          ),
                          Text(
                            '${livePeer.outputName} (+${livePeer.totalLatencyMs}ms) • ${livePeer.batteryLevel}%',
                            style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.7)),
                          ),
                        ],
                      ),
                    ),
                    IconButton.filledTonal(
                      onPressed: () {
                        host.setPeerMuted(livePeer.id, !livePeer.hostMuted);
                        setSheetState(() {});
                      },
                      icon: Icon(
                        livePeer.hostMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                        color: livePeer.hostMuted ? Colors.redAccent : cs.secondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text('Individual Playback Volume', style: TextStyle(fontWeight: FontWeight.w600)),
                    Text('${(livePeer.hostVolume * 100).round()}%'),
                  ],
                ),
                Slider(
                  value: livePeer.hostVolume,
                  onChanged: (v) {
                    host.setPeerVolume(livePeer.id, v);
                    setSheetState(() {});
                  },
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text('Sync Trim (Fine-Tune)', style: TextStyle(fontWeight: FontWeight.w600)),
                    Text('${livePeer.hostTrimMs >= 0 ? "+" : ""}${livePeer.hostTrimMs} ms'),
                  ],
                ),
                Slider(
                  min: -250,
                  max: 350,
                  divisions: 60,
                  value: livePeer.hostTrimMs.toDouble(),
                  onChanged: (v) {
                    host.setPeerTrimMs(livePeer.id, v.round());
                    setSheetState(() {});
                  },
                ),
                const SizedBox(height: 6),
                SegmentedButton<StereoMode>(
                  segments: const [
                    ButtonSegment(value: StereoMode.leftOnly, label: Text('Left')),
                    ButtonSegment(value: StereoMode.stereo, label: Text('Stereo')),
                    ButtonSegment(value: StereoMode.rightOnly, label: Text('Right')),
                  ],
                  selected: {livePeer.hostStereoMode},
                  onSelectionChanged: (s) {
                    host.setPeerStereoMode(livePeer.id, s.first);
                    setSheetState(() {});
                  },
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    if (isSelf)
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () async {
                            await widget.client.saveCurrentOutputTrim();
                            if (ctx.mounted) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                SnackBar(content: Text('Saved sync offset for ${livePeer.outputName}')),
                              );
                            }
                          },
                          icon: const Icon(Icons.bookmark_added_outlined),
                          label: const Text('Save Sync Trim'),
                        ),
                      )
                    else
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: livePeer.micAllowed || livePeer.micRequested
                              ? () async {
                                  await host.setMicPermission(livePeer.id, !livePeer.micAllowed);
                                  if (ctx.mounted) setSheetState(() {});
                                }
                              : null,
                          icon: Icon(livePeer.micAllowed ? Icons.mic_off_rounded : Icons.mic_rounded),
                          label: Text(
                            livePeer.micAllowed
                                ? 'Mute Mic'
                                : (livePeer.micRequested ? 'Allow Mic' : 'Guest Must Request'),
                          ),
                        ),
                      ),
                    if (!isSelf) ...[
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.redAccent,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () {
                            host.kickPeer(livePeer.id);
                            Navigator.pop(ctx);
                          },
                          icon: const Icon(Icons.link_off_rounded),
                          label: const Text('Remove'),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final easy = widget.prefs.easyMode;
    final activeError = widget.host.lastError ?? widget.client.lastError;
    final hostNotif = widget.host.latestNotification;
    final statusNotice = _isPairingWifi
        ? 'Connecting to Host Hotspot Wi-Fi — tap Connect if Android asks...'
        : widget.client.statusNotice;
    final c = widget.client;

    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        _buildStatusBanner(cs, easy),

        if (c.micGranted) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.redAccent, width: 1.5),
            ),
            child: Row(
              children: [
                const Icon(Icons.mic_rounded, color: Colors.redAccent),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    'MICROPHONE IS LIVE — Room speakers can hear you now',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                  ),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.redAccent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                  onPressed: c.releaseMic,
                  child: const Text('Stop Mic'),
                ),
              ],
            ),
          ),
        ] else if (c.isSomeoneSpeaking && (c.activeSpeakerName ?? '').isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cs.secondary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.secondary.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                Icon(Icons.record_voice_over_rounded, color: cs.secondary, size: 19),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Live Intercom: ${c.activeSpeakerName} is speaking',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
          ),
        ],

        if (statusNotice != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2.2, color: cs.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    statusNotice,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
                if (!_isPairingWifi)
                  TextButton(onPressed: widget.client.disconnect, child: const Text('Cancel')),
              ],
            ),
          ),
        ],
        if (hostNotif != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                Icon(Icons.notifications_active_rounded, color: cs.primary, size: 19),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(hostNotif, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                ),
              ],
            ),
          ),
        ],
        if (activeError != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.redAccent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.4)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.error_outline_rounded, color: Colors.redAccent),
                    const SizedBox(width: 10),
                    Expanded(child: Text(activeError, style: const TextStyle(fontSize: 13))),
                  ],
                ),
                if (widget.host.lastHotspotNeedsLocation && Platform.isAndroid) ...[
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    onPressed: NativeBridge.openLocationSettings,
                    child: const Text('Turn ON Location (GPS)'),
                  ),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Row(
              children: [
                Expanded(
                  child: _segmentButton(
                    label: easy ? 'Join & Listen' : 'Join Speaker',
                    icon: Icons.headphones_rounded,
                    active: !isHostTab,
                    onTap: () => setState(() => isHostTab = false),
                    cs: cs,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _segmentButton(
                    label: easy ? 'Host & Control' : 'Host Studio',
                    icon: Icons.podcasts_rounded,
                    active: isHostTab,
                    onTap: () => setState(() => isHostTab = true),
                    cs: cs,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (isHostTab) _buildCleanHostConsole(cs, easy) else _buildGuestConsole(cs, easy),
      ],
    );
  }

  Widget _buildStatusBanner(ColorScheme cs, bool easy) {
    final connected = widget.client.isConnected;
    final encrypted = widget.client.isEncryptedSession;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: connected ? cs.secondary.withValues(alpha: 0.14) : cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: connected ? cs.secondary.withValues(alpha: 0.4) : cs.outline),
      ),
      child: Row(
        children: [
          Icon(
            encrypted ? Icons.verified_user_rounded : Icons.wifi_tethering_rounded,
            color: connected ? cs.secondary : cs.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  connected ? '${widget.client.connectedRoomName} • Encrypted' : 'Local Encrypted Sync Ready',
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                ),
                Text(
                  connected
                      ? '${widget.client.peers.length} device(s) • ${widget.client.lastRttMs}ms ping • Target ${widget.client.roomMaxLatencyMs}ms'
                      : 'Works over local Wi-Fi or Hotspot with no cloud servers',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurface.withValues(alpha: 0.68)),
                ),
              ],
            ),
          ),
          if (connected)
            TextButton(
              onPressed: () {
                widget.client.disconnect();
                if (widget.host.isRunning) widget.host.stopRoom();
              },
              child: const Text('Leave'),
            ),
        ],
      ),
    );
  }

  Widget _segmentButton({
    required String label,
    required IconData icon,
    required bool active,
    required VoidCallback onTap,
    required ColorScheme cs,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 10),
        decoration: BoxDecoration(
          color: active ? cs.primary : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 19, color: active ? cs.onPrimary : cs.onSurface.withValues(alpha: 0.7)),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: active ? cs.onPrimary : cs.onSurface.withValues(alpha: 0.75),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCleanHostConsole(ColorScheme cs, bool easy) {
    final host = widget.host;
    final c = widget.client;
    final maxMs = c.trackDuration.inMilliseconds;
    final curMs = c.trackPosition.inMilliseconds.clamp(0, maxMs > 0 ? maxMs : 1);
    final pendingList = host.pendingRequests;
    final micRequests = host.micRequestingPeers;

    if (!host.isRunning) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Start a Synchronized Room', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              TextField(controller: _roomCtrl, decoration: const InputDecoration(labelText: 'Room Name')),
              const SizedBox(height: 14),
              ElevatedButton.icon(
                onPressed: () => _startHostRoom(createOfflineHotspot: false),
                icon: const Icon(Icons.play_circle_fill_rounded),
                label: const Text('Start Room on Current Wi-Fi'),
              ),
              if (Platform.isAndroid) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () => _startHostRoom(createOfflineHotspot: true),
                  icon: const Icon(Icons.wifi_tethering_rounded),
                  label: const Text('Create 1-Tap Local Hotspot Room'),
                ),
              ],
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _openHotspotSettingsHelper,
                icon: const Icon(Icons.settings_input_antenna_rounded, size: 18),
                label: Text(
                  Platform.isWindows
                      ? 'Open Windows Mobile Hotspot Settings'
                      : 'No Wi-Fi? Open Phone Hotspot Settings',
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (pendingList.isNotEmpty) ...[
          Card(
            color: cs.primary.withValues(alpha: 0.14),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.person_add_alt_1_rounded, color: cs.primary),
                      const SizedBox(width: 8),
                      Text(
                        'Waiting for Your Approval (${pendingList.length})',
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ...pendingList.map(
                    (req) => Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(req.name, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5)),
                                Text(
                                  '${req.platform} • ${req.remoteIp}',
                                  style: TextStyle(fontSize: 12, color: cs.onSurface.withValues(alpha: 0.7)),
                                ),
                              ],
                            ),
                          ),
                          OutlinedButton(onPressed: () => host.rejectPendingPeer(req.id), child: const Text('Decline')),
                          const SizedBox(width: 8),
                          FilledButton(onPressed: () => host.admitPendingPeer(req.id), child: const Text('Admit')),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],

        if (micRequests.isNotEmpty) ...[
          Card(
            color: cs.secondary.withValues(alpha: 0.14),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.mic_rounded, color: cs.secondary),
                      const SizedBox(width: 8),
                      const Text('Microphone Request', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ...micRequests.map(
                    (peer) => Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text('${peer.name} wants to speak', style: const TextStyle(fontWeight: FontWeight.w700)),
                          ),
                          OutlinedButton(
                            onPressed: () => host.setMicPermission(peer.id, false),
                            child: const Text('Decline'),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: () => host.setMicPermission(peer.id, true),
                            child: const Text('Allow Mic'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],

        Row(
          children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _openQrInviteSheet,
                icon: const Icon(Icons.qr_code_2_rounded),
                label: Text('QR / PIN (${host.manualPin})'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _openPlaylistSheet,
                icon: const Icon(Icons.queue_music_rounded),
                label: Text('Queue (${host.playlist.length})'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),

        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      host.isLiveSystemBroadcast ? Icons.sensors_rounded : Icons.music_note_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _isAddingSongs ? 'Importing songs safely...' : host.currentTrackName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Add Songs',
                      onPressed: _isAddingSongs ? null : _pickMultipleSongs,
                      icon: const Icon(Icons.playlist_add_rounded),
                    ),
                  ],
                ),
                if (host.isLiveSystemBroadcast) ...[
                  const SizedBox(height: 6),
                  Text(
                    'All receivers dynamically sync to ${host.maxRoomLatencyMs}ms. Tip: Lower Host speaker volume if echoing against wireless speakers (OS cannot delay local app playback).',
                    style: TextStyle(fontSize: 11.5, color: cs.onSurface.withValues(alpha: 0.7)),
                  ),
                ],
                if (maxMs > 0 && !host.isLiveSystemBroadcast) ...[
                  Slider(
                    min: 0,
                    max: maxMs.toDouble(),
                    value: curMs.toDouble(),
                    onChanged: (v) => host.broadcastSeek(v.round()),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_formatDuration(c.trackPosition), style: const TextStyle(fontSize: 12)),
                      Text(_formatDuration(c.trackDuration), style: const TextStyle(fontSize: 12)),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton.filledTonal(
                      onPressed: host.playlist.length > 1 ? () => host.previousTrack(autoPlay: true) : null,
                      icon: const Icon(Icons.skip_previous_rounded),
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14)),
                      onPressed: host.currentTrackPath == null
                          ? _pickMultipleSongs
                          : () => host.isPlaying ? host.broadcastPause() : host.broadcastPlay(),
                      icon: Icon(
                        host.currentTrackPath == null
                            ? Icons.add_rounded
                            : (host.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                      ),
                      label: Text(
                        host.currentTrackPath == null ? 'Add Music' : (host.isPlaying ? 'Pause' : 'Play All'),
                      ),
                    ),
                    IconButton.filledTonal(
                      onPressed: host.playlist.length > 1 ? () => host.nextTrack(autoPlay: true) : null,
                      icon: const Icon(Icons.skip_next_rounded),
                    ),
                    IconButton.filled(
                      style: IconButton.styleFrom(backgroundColor: Colors.redAccent, foregroundColor: Colors.white),
                      tooltip: 'STOP ALL DEVICES',
                      onPressed: host.broadcastStopAll,
                      icon: const Icon(Icons.stop_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: host.isLiveSystemBroadcast ? Colors.redAccent : cs.secondary,
                          side: BorderSide(color: host.isLiveSystemBroadcast ? Colors.redAccent : cs.secondary),
                        ),
                        onPressed: _toggleLiveSystemBroadcast,
                        icon: Icon(
                          host.isLiveSystemBroadcast ? Icons.stop_circle_rounded : Icons.cast_connected_rounded,
                          size: 18,
                        ),
                        label: Text(
                          host.isLiveSystemBroadcast ? 'Stop Cast' : 'Cast Audio',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: c.micGranted ? Colors.redAccent : cs.primary,
                          side: BorderSide(color: c.micGranted ? Colors.redAccent : cs.primary),
                        ),
                        onPressed: _toggleLocalIntercomMic,
                        icon: Icon(c.micGranted ? Icons.mic_off_rounded : Icons.mic_rounded, size: 18),
                        label: Text(c.micGranted ? 'Stop Mic' : 'Host Mic', overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 26),
                Row(
                  children: [
                    IconButton(
                      onPressed: () => host.setGlobalMuted(!host.globalMuted),
                      icon: Icon(
                        host.globalMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                        color: host.globalMuted ? Colors.redAccent : cs.primary,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Master Room Volume (${(host.masterVolume * 100).round()}%)',
                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
                          ),
                          Slider(value: host.masterVolume, onChanged: host.setMasterVolume),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),

        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('Connected Devices (${host.peers.length})', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                    ActionChip(
                      avatar: const Icon(Icons.graphic_eq_rounded, size: 16),
                      label: const Text('Test Sync Click', style: TextStyle(fontSize: 12)),
                      onPressed: host.broadcastSyncClick,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ...host.peers.values.map((peer) {
                  final isSelf = peer.id == host.hostSelfPeerId;
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: CircleAvatar(
                      backgroundColor: cs.primary.withValues(alpha: 0.14),
                      child: Icon(_outputIcon(peer.outputType), color: cs.primary, size: 20),
                    ),
                    title: Text('${peer.name}${isSelf ? " (Host)" : ""}', style: const TextStyle(fontWeight: FontWeight.w700)),
                    subtitle: Text(
                      '${peer.outputName} • +${peer.totalLatencyMs}ms${peer.micAllowed ? " • LIVE MIC" : (peer.micRequested ? " • Mic Request" : "")}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: Icon(
                            peer.hostMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                            color: peer.hostMuted ? Colors.redAccent : cs.secondary,
                            size: 20,
                          ),
                          onPressed: () => host.setPeerMuted(peer.id, !peer.hostMuted),
                        ),
                        const Icon(Icons.tune_rounded, size: 19),
                      ],
                    ),
                    onTap: () => _openDeviceControlSheet(peer),
                  );
                }),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildGuestConsole(ColorScheme cs, bool easy) {
    final rooms = widget.client.nearbyRooms.values.toList();
    final c = widget.client;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  easy ? 'Tap a Room to Start Listening' : 'Nearby Rooms (Encrypted Join)',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                if (rooms.isEmpty)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.07),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Text(
                      'Looking for nearby rooms...\nTap "Scan Host QR Code" below for instant connection without typing.',
                      style: TextStyle(height: 1.4),
                    ),
                  )
                else
                  ...rooms.map(
                    (room) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: ElevatedButton(
                        onPressed: () => _promptPinForRoom(room),
                        child: Row(
                          children: [
                            const Icon(Icons.lock_outline_rounded),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(room.hostName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                                  Text(
                                    '${room.peerCount}/${room.maxPeers} speakers • Tap & Enter 6-Digit PIN',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(Icons.arrow_forward_rounded),
                          ],
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: _scanQrToJoin,
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                  label: const Text('Scan Host QR Code (Fastest — No PIN Needed)'),
                ),
                TextButton(
                  onPressed: () => setState(() => showManualEntry = !showManualEntry),
                  child: Text(showManualEntry ? 'Hide Manual Entry' : 'Enter Host IP & 6-Digit PIN Manually'),
                ),
                if (showManualEntry) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(controller: _ipCtrl, decoration: const InputDecoration(labelText: 'Host IP (192.168.x.x)')),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _pinCtrl,
                          keyboardType: TextInputType.number,
                          maxLength: 6,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          decoration: const InputDecoration(labelText: '6-Digit PIN', counterText: ''),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ElevatedButton(
                    onPressed: () => c.connect(
                      ip: _ipCtrl.text.trim(),
                      port: HostEngine.wsHttpPort,
                      credential: _pinCtrl.text.trim(),
                      authMode: 'pin',
                      maxRetries: 3,
                    ),
                    child: const Text('Connect Securely'),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      c.isLiveBroadcastReceiving ? Icons.sensors_rounded : Icons.music_note_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        c.isCachingTrack ? 'Syncing song locally...' : c.currentTrackName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Output: ${c.mixer.detectedOutputLabel}',
                        style: TextStyle(fontSize: 12, color: cs.secondary, fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (c.isConnected)
                      TextButton(
                        onPressed: () async {
                          await c.saveCurrentOutputTrim();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Saved sync offset for ${c.mixer.outputName}')),
                            );
                          }
                        },
                        child: Text(
                          c.hasSavedCalibration ? 'Update Sync Save' : 'Save Sync Trim',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Sync OS Media Volume with Host', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  subtitle: const Text(
                    'Adjusts Android/Windows media volume when Host moves Master Volume (optional 85% software cap)',
                    style: TextStyle(fontSize: 12),
                  ),
                  value: c.syncHardwareVolume,
                  onChanged: c.setSyncHardwareVolume,
                ),
                Slider(value: c.userVolume, onChanged: c.setVolume),
                const Divider(height: 18),
                if (c.micGranted)
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent, foregroundColor: Colors.white),
                    onPressed: c.releaseMic,
                    icon: const Icon(Icons.mic_off_rounded),
                    label: const Text('Microphone Live — Tap to Stop Speaking'),
                  )
                else
                  OutlinedButton.icon(
                    onPressed: c.isConnected ? _toggleLocalIntercomMic : null,
                    icon: const Icon(Icons.mic_rounded),
                    label: Text(
                      c.micRequested ? 'Waiting for Host Approval (Tap to Cancel)' : 'Ask Host Permission to Speak',
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

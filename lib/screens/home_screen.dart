import 'dart:async';
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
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
          const SnackBar(content: Text('Not a valid ChorusHere room QR code.')),
        );
      }
      return;
    }

    setState(() => isHostTab = false);

    if (Platform.isAndroid &&
        payload.wifiSsid != null &&
        payload.wifiSsid!.isNotEmpty &&
        mounted) {
      final allowWifi = await TransparentPermissionHelper.requestWithExplanation(
        context: context,
        consentKey: 'auto_join_wifi_${payload.wifiSsid}',
        icon: Icons.wifi_lock_rounded,
        title: 'Auto-Connect to Offline Room Wi-Fi',
        whatWeNeed: 'Switch Wi-Fi to "${payload.wifiSsid}" and keep offline lock enabled.',
        whyWeNeedIt:
            'Joins the Host hotspot automatically with no manual settings and prevents Android from dropping back to mobile data.',
        whereDataGoes: 'Direct local link to the Host only. Zero internet traffic.',
      );
      if (allowWifi) {
        await NativeBridge.connectToWifi(payload.wifiSsid!, payload.wifiPass ?? '');
        await Future.delayed(const Duration(milliseconds: 800));
      }
    }

    await widget.client.connect(ip: payload.ip, port: payload.port, pin: payload.pin);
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
          ? 'Create 1-Tap Offline Room Hotspot'
          : 'Host Room on Current Wi-Fi',
      whatWeNeed: createOfflineHotspot
          ? 'Local Wi-Fi Hotspot, Nearby Devices, and Speaker Volume Sync access.'
          : 'Local Wi-Fi hosting, Bluetooth output detection, and Speaker Volume Sync access.',
      whyWeNeedIt:
          'Allows nearby phones, PCs, and speakers to stay locked in exact audio and volume sync 100% offline.',
      whereDataGoes: '100% private local network. Zero internet or cloud servers.',
      osPermission: Platform.isAndroid
          ? (createOfflineHotspot ? Permission.locationWhenInUse : Permission.nearbyWifiDevices)
          : null,
    );
    if (!ok) return;

    if (Platform.isAndroid) {
      await Permission.nearbyWifiDevices.request();
      await Permission.bluetoothConnect.request();
    }

    final started = createOfflineHotspot
        ? await widget.host.startOfflineHotspotAndRoom(_roomCtrl.text)
        : await widget.host.startRoom(_roomCtrl.text);
    if (!started) return;

    widget.host.hostSelfPeerId = widget.client.deviceId;
    await widget.client.connect(
      ip: '127.0.0.1',
      port: HostEngine.wsHttpPort,
      pin: widget.host.sessionPin,
      isHostSelf: true,
    );
  }

  /// Crash-proof, low-RAM streamed audio picker (prevents OutOfMemory on Xiaomi/Android!)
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

          // Only stream-copy if Android returned a content:// URI without a direct File path
          if (usablePath.isEmpty ||
              usablePath.startsWith('content://') ||
              !await File(usablePath).exists()) {
            final safeName = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
            final copyPath =
                '${tempDir.path}/picked_${DateTime.now().microsecondsSinceEpoch}_$safeName';
            final outFile = File(copyPath);
            final sink = outFile.openWrite();
            try {
              await sink.addStream(f.openRead());
              await sink.flush();
            } finally {
              await sink.close();
            }
            usablePath = copyPath;
          }
          picked.add(PlaylistTrack(path: usablePath, name: fileName));
        } catch (_) {
          // Skip unreadable file safely instead of crashing
        }
      }

      if (picked.isNotEmpty) {
        await widget.host.addTracksToPlaylist(picked);
      }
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
      title: 'Broadcast All Device Audio',
      whatWeNeed: Platform.isWindows
          ? 'Windows WASAPI System Audio Loopback access.'
          : 'Android Internal Media Capture + Notification access.',
      whyWeNeedIt:
          'Play YouTube, Spotify, Chrome, or any app in the background while every connected speaker plays in dynamic sync.',
      whereDataGoes: 'Streams locally over your Wi-Fi/Hotspot only. Never recorded or uploaded.',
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
        const SnackBar(content: Text('Tap a nearby room or enter Host IP & PIN below.')),
      );
      return;
    }

    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: 'camera_qr_scan',
      icon: Icons.qr_code_scanner_rounded,
      title: 'Camera & Bluetooth Output Detection',
      whatWeNeed: 'Temporary rear camera access and Bluetooth audio device detection.',
      whyWeNeedIt:
          'Scans the Host QR code 100% offline and detects any Bluetooth soundbar or wearable so sync adjusts automatically.',
      whereDataGoes: 'Zero photos saved or uploaded. Stays strictly on your local network.',
      osPermission: Permission.camera,
    );
    if (!ok || !mounted) return;
    await Permission.bluetoothConnect.request();

    final raw = await NativeBridge.scanQrOffline();
    if (raw != null && raw.isNotEmpty) {
      await _handleQrPayload(raw);
    }
  }

  Future<void> _requestIntercomMic() async {
    final ok = await TransparentPermissionHelper.requestWithExplanation(
      context: context,
      consentKey: 'intercom_mic',
      icon: Icons.mic_rounded,
      title: 'Microphone Access for Room Intercom',
      whatWeNeed: 'Access to your device microphone.',
      whyWeNeedIt: 'So everyone in the room hears you once the Host approves your mic.',
      whereDataGoes: 'Streams locally to connected speakers only. Never recorded or uploaded.',
      osPermission: Permission.microphone,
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

  // --- CLEAN BOTTOM SHEETS FOR HOST ---

  void _openQrInviteSheet() {
    final host = widget.host;
    final cs = Theme.of(context).colorScheme;
    final qrData = QrRoomPayload(
      hostName: host.roomName,
      ip: host.localIp,
      port: HostEngine.wsHttpPort,
      pin: host.sessionPin,
      wifiSsid: host.hotspotSsid,
      wifiPass: host.hotspotPass,
    ).encode();

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 6, 24, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(host.roomName, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
            const SizedBox(height: 6),
            Text(
              'Scan with ChorusHere or any phone camera to join offline',
              style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.7)),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: cs.outline),
              ),
              child: QrImageView(data: qrData, size: 210),
            ),
            const SizedBox(height: 16),
            Text(
              'PIN: ${host.sessionPin}   •   IP: ${host.localIp}',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.primary),
            ),
            if (host.hasOfflineHotspot) ...[
              const SizedBox(height: 6),
              Text(
                'Auto Wi-Fi: ${host.hotspotSsid}  (Pass: ${host.hotspotPass})',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.secondary),
              ),
            ],
            if (host.detectedLanIps.length > 1) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: host.detectedLanIps
                    .map(
                      (ip) => ChoiceChip(
                        label: Text(ip),
                        selected: host.localIp == ip,
                        onSelected: (_) {
                          host.selectLanIp(ip);
                          Navigator.pop(context);
                          _openQrInviteSheet();
                        },
                      ),
                    )
                    .toList(),
              ),
            ],
          ],
        ),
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
                        ? const Center(
                            child: Text('No songs yet. Tap "Add Songs" to pick 1 or many tracks.'),
                          )
                        : ListView.builder(
                            controller: scrollCtrl,
                            itemCount: host.playlist.length,
                            itemBuilder: (_, idx) {
                              final item = host.playlist[idx];
                              final active = idx == host.currentTrackIndex;
                              return ListTile(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                tileColor: active ? cs.primary.withValues(alpha: 0.12) : null,
                                leading: Icon(
                                  active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                                  color: active ? cs.primary : null,
                                ),
                                title: Text(
                                  item.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                                  ),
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
                    const Text('Individual Volume', style: TextStyle(fontWeight: FontWeight.w600)),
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
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () {
                          host.setMicPermission(livePeer.id, !livePeer.micAllowed);
                          setSheetState(() {});
                        },
                        icon: Icon(livePeer.micAllowed ? Icons.mic_off_rounded : Icons.mic_rounded),
                        label: Text(livePeer.micAllowed ? 'Mute Mic' : 'Allow Mic'),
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

    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        _buildStatusBanner(cs, easy),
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
                  child: Text(
                    hostNotif,
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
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
            child: Row(
              children: [
                const Icon(Icons.error_outline_rounded, color: Colors.redAccent),
                const SizedBox(width: 10),
                Expanded(child: Text(activeError, style: const TextStyle(fontSize: 13))),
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
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: connected ? cs.secondary.withValues(alpha: 0.14) : cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: connected ? cs.secondary.withValues(alpha: 0.4) : cs.outline,
        ),
      ),
      child: Row(
        children: [
          Icon(
            connected ? Icons.check_circle_rounded : Icons.wifi_tethering_rounded,
            color: connected ? cs.secondary : cs.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  connected
                      ? widget.client.connectedRoomName
                      : '100% Offline Auto-Sync Ready',
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                ),
                Text(
                  connected
                      ? '${widget.client.peers.length} synced • ${widget.client.lastRttMs}ms ping • Sync Target ${widget.client.roomMaxLatencyMs}ms'
                      : 'No internet needed — Wi-Fi Lock stays connected',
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
            Icon(
              icon,
              size: 19,
              color: active ? cs.onPrimary : cs.onSurface.withValues(alpha: 0.7),
            ),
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

  /// SIMPLIFIED, EXECUTIVE HOST CONSOLE (All Controls, Zero Clutter)
  Widget _buildCleanHostConsole(ColorScheme cs, bool easy) {
    final host = widget.host;
    final c = widget.client;
    final maxMs = c.trackDuration.inMilliseconds;
    final curMs = c.trackPosition.inMilliseconds.clamp(0, maxMs > 0 ? maxMs : 1);

    if (!host.isRunning) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Start a Synchronized Room',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _roomCtrl,
                decoration: const InputDecoration(labelText: 'Room Name'),
              ),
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
                  label: const Text('Create 1-Tap Offline Room Hotspot'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Clean Room Action Bar (QR Invite + Queue)
        Row(
          children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _openQrInviteSheet,
                icon: const Icon(Icons.qr_code_2_rounded),
                label: Text('QR / PIN (${host.sessionPin})'),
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

        // 2. Focused Master Audio Deck
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      host.isLiveSystemBroadcast
                          ? Icons.sensors_rounded
                          : Icons.music_note_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _isAddingSongs
                            ? 'Importing songs safely...'
                            : host.currentTrackName,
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

                // Primary Transport Controls (Prev / Play-Pause / Next / STOP ALL)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton.filledTonal(
                      onPressed: host.playlist.length > 1
                          ? () => host.previousTrack(autoPlay: true)
                          : null,
                      icon: const Icon(Icons.skip_previous_rounded),
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                      ),
                      onPressed: host.currentTrackPath == null
                          ? _pickMultipleSongs
                          : () => host.isPlaying
                              ? host.broadcastPause()
                              : host.broadcastPlay(),
                      icon: Icon(
                        host.currentTrackPath == null
                            ? Icons.add_rounded
                            : (host.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                      ),
                      label: Text(
                        host.currentTrackPath == null
                            ? 'Add Music'
                            : (host.isPlaying ? 'Pause' : 'Play All'),
                      ),
                    ),
                    IconButton.filledTonal(
                      onPressed: host.playlist.length > 1
                          ? () => host.nextTrack(autoPlay: true)
                          : null,
                      icon: const Icon(Icons.skip_next_rounded),
                    ),
                    IconButton.filled(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.redAccent,
                        foregroundColor: Colors.white,
                      ),
                      tooltip: 'STOP ALL DEVICES',
                      onPressed: host.broadcastStopAll,
                      icon: const Icon(Icons.stop_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Background Any-App Broadcast Toggle
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor:
                        host.isLiveSystemBroadcast ? Colors.redAccent : cs.secondary,
                    side: BorderSide(
                      color: host.isLiveSystemBroadcast ? Colors.redAccent : cs.secondary,
                    ),
                  ),
                  onPressed: _toggleLiveSystemBroadcast,
                  icon: Icon(
                    host.isLiveSystemBroadcast
                        ? Icons.stop_circle_rounded
                        : Icons.cast_connected_rounded,
                  ),
                  label: Text(
                    host.isLiveSystemBroadcast
                        ? 'Stop Live Any-App Broadcast'
                        : 'Broadcast Any App (YouTube, Spotify, Browser)',
                  ),
                ),

                const Divider(height: 26),

                // Unified Master Volume (Syncs real speaker volume across ALL connected devices!)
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
                          Slider(
                            value: host.masterVolume,
                            onChanged: host.setMasterVolume,
                          ),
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

        // 3. Clean Compact Device List (Tap any device for full individual controls!)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Connected Devices (${host.peers.length})',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                    ),
                    Text(
                      'Tap device to tune',
                      style: TextStyle(fontSize: 12, color: cs.onSurface.withValues(alpha: 0.6)),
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
                    title: Text(
                      '${peer.name}${isSelf ? " (Host)" : ""}',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(
                      '${peer.outputName} • +${peer.totalLatencyMs}ms${peer.micRequested ? " • Mic Request!" : ""}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: Icon(
                            peer.hostMuted
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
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

  /// CLEAN GUEST SPEAKER CONSOLE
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
                  easy ? 'Tap a Room to Start Listening' : 'Nearby Rooms (1-Tap Offline Join)',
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
                      'Looking for nearby rooms...\nScan the Host QR code below to auto-connect Wi-Fi and sync in one tap.',
                      style: TextStyle(height: 1.4),
                    ),
                  )
                else
                  ...rooms.map(
                    (room) => Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: ElevatedButton(
                        onPressed: () => c.connect(
                          ip: room.ip,
                          port: room.port,
                          pin: room.pin,
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.speaker_rounded),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    room.hostName,
                                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                                  ),
                                  Text(
                                    '${room.peerCount} synced • Tap to Join',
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
                  label: const Text('Scan Host QR (Auto Wi-Fi + Sync)'),
                ),
                TextButton(
                  onPressed: () => setState(() => showManualEntry = !showManualEntry),
                  child: Text(
                    showManualEntry ? 'Hide Manual Entry' : 'Connect Using IP & PIN Manually',
                  ),
                ),
                if (showManualEntry) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: _ipCtrl,
                          decoration: const InputDecoration(labelText: 'Host IP'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _pinCtrl,
                          decoration: const InputDecoration(labelText: 'PIN'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ElevatedButton(
                    onPressed: () => c.connect(
                      ip: _ipCtrl.text.trim(),
                      port: HostEngine.wsHttpPort,
                      pin: _pinCtrl.text.trim(),
                    ),
                    child: const Text('Connect Now'),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),

        // Guest Now Playing + Hardware Volume Sync Consent
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      c.isLiveBroadcastReceiving
                          ? Icons.sensors_rounded
                          : Icons.music_note_rounded,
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
                Text(
                  'Output: ${c.mixer.detectedOutputLabel}',
                  style: TextStyle(fontSize: 12, color: cs.secondary, fontWeight: FontWeight.w600),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Allow Host to Sync Speaker Volume',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text(
                    'Matches this device\'s physical volume to the Host (safe 85% cap)',
                    style: TextStyle(fontSize: 12),
                  ),
                  value: c.syncHardwareVolume,
                  onChanged: c.setSyncHardwareVolume,
                ),
                Slider(value: c.userVolume, onChanged: c.setVolume),
                const Divider(height: 18),
                if (c.micGranted)
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.redAccent,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: c.releaseMic,
                    icon: const Icon(Icons.mic_off_rounded),
                    label: const Text('You Are Live — Tap to Stop Speaking'),
                  )
                else
                  OutlinedButton.icon(
                    onPressed:
                        c.isConnected && !c.micRequested ? _requestIntercomMic : null,
                    icon: const Icon(Icons.mic_rounded),
                    label: Text(
                      c.micRequested
                          ? 'Waiting for Host Approval...'
                          : 'Ask Host Permission to Speak',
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

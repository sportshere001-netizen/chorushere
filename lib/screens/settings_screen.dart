import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/app_logger.dart';
import '../services/client_engine.dart';
import '../services/host_engine.dart';
import '../services/preferences_service.dart';

class SettingsScreen extends StatefulWidget {
  final PreferencesService prefs;
  final ClientEngine client;
  final HostEngine host;

  const SettingsScreen({
    super.key,
    required this.prefs,
    required this.client,
    required this.host,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _nameCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.prefs.deviceName);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  void _openDiagnosticsSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.9,
        builder: (_, scrollCtrl) => ValueListenableBuilder<int>(
          valueListenable: AppLogger.version,
          builder: (_, __, ___) {
            final logs = AppLogger.entries.reversed.toList();
            return Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Local Diagnostics (${logs.length})',
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                      ),
                      Row(
                        children: [
                          TextButton.icon(
                            onPressed: logs.isEmpty
                                ? null
                                : () {
                                    Clipboard.setData(
                                      ClipboardData(text: AppLogger.exportAll()),
                                    );
                                    ScaffoldMessenger.of(ctx).showSnackBar(
                                      const SnackBar(content: Text('Diagnostics copied')),
                                    );
                                  },
                            icon: const Icon(Icons.copy_rounded, size: 17),
                            label: const Text('Copy'),
                          ),
                          TextButton(
                            onPressed: logs.isEmpty ? null : AppLogger.clear,
                            child: const Text('Clear'),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const Text(
                    'Stored only in local device RAM (never uploaded anywhere).',
                    style: TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: logs.isEmpty
                        ? const Center(child: Text('No diagnostic events recorded yet.'))
                        : ListView.builder(
                            controller: scrollCtrl,
                            itemCount: logs.length,
                            itemBuilder: (_, idx) {
                              final entry = logs[idx];
                              final color = entry.level == LogLevel.error
                                  ? Colors.redAccent
                                  : (entry.level == LogLevel.warn
                                      ? Colors.orangeAccent
                                      : null);
                              return Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Text(
                                  entry.formatted,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.5,
                                    color: color,
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.prefs;
    final c = widget.client;
    final h = widget.host;
    final cs = Theme.of(context).colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Appearance & Accessibility',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                SegmentedButton<ThemeMode>(
                  segments: const [
                    ButtonSegment(value: ThemeMode.system, icon: Icon(Icons.brightness_auto), label: Text('Auto')),
                    ButtonSegment(value: ThemeMode.light, icon: Icon(Icons.light_mode), label: Text('Light')),
                    ButtonSegment(value: ThemeMode.dark, icon: Icon(Icons.dark_mode), label: Text('Dark')),
                  ],
                  selected: {p.themeMode},
                  onSelectionChanged: (set) => p.setThemeMode(set.first),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Easy Mode (Larger Text & Simple Labels)',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text('Recommended for elders and quick one-tap operation'),
                  value: p.easyMode,
                  onChanged: p.setEasyMode,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _nameCtrl,
                  maxLength: 32,
                  decoration: InputDecoration(
                    labelText: 'This Device Name',
                    counterText: '',
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.check_rounded),
                      onPressed: () {
                        p.setDeviceName(_nameCtrl.text);
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Device name saved')),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Security & Room Telemetry Card
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.shield_outlined, color: cs.secondary),
                    const SizedBox(width: 8),
                    const Text(
                      'Session Security & Diagnostics',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Encryption: X25519 Key Exchange + ChaCha20-Poly1305 AEAD\n'
                  'Discovery: Zero-secret LAN beacon (PIN & passwords never broadcast)\n'
                  '${h.isRunning ? "Host Telemetry: ${h.peers.length}/${HostEngine.maxPeers} peers • ${h.activeRelayCount} relays • ${h.encryptedPacketsSent} encrypted pkts • ${h.rateLimiter.totalBlockedCount} blocked" : "Client Status: ${c.isEncryptedSession ? "Encrypted & Authenticated" : "Idle"}"}',
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurface.withValues(alpha: 0.78)),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Require Host Approval for PIN Joins'),
                  subtitle: const Text('Prompts Host to tap Admit when someone joins with the 6-digit PIN'),
                  value: h.requireHostApprovalForPin,
                  onChanged: h.setRequireHostApproval,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.terminal_rounded),
                  title: const Text('View Local Diagnostics & Logs'),
                  subtitle: const Text('Inspect connection, sync & security events offline'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _openDiagnosticsSheet,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Hardware, Battery & Thermal Safety Card
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Device Safety & Battery Guard',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.secondary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        c.isCharging ? Icons.battery_charging_full : Icons.battery_std,
                        color: cs.secondary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Battery: ${c.batteryLevel}% (${c.isCharging ? "Plugged In" : "On Battery"}) • '
                          '${c.isEcoModeActive ? "Eco Thermal Guard Active" : "Optimal Health"}',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Safe Volume Guard (85% Cap)'),
                  subtitle: const Text('Protects phone speakers and ears from sudden spikes'),
                  value: p.safeVolumeGuard,
                  onChanged: p.setSafeVolumeGuard,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Battery & Heat Shield'),
                  subtitle: const Text('Automatically switches to Eco-Listener Mode below 25% battery'),
                  value: p.ecoBatteryGuard,
                  onChanged: p.setEcoBatteryGuard,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Allow Load-Sharing Relay (When Healthy)'),
                  subtitle: const Text('Helps scale rooms to 50–100 devices without heating the Host'),
                  value: p.allowRelaySharing,
                  onChanged: p.setAllowRelaySharing,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Privacy & Permission Transparency Center
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Privacy & Permission Center',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                const Text(
                  'ChorusHere runs offline over local Wi-Fi or Hotspot. No internet servers, no ads, no analytics, and no personal data collection.',
                  style: TextStyle(fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 12),
                if (Platform.isAndroid || Platform.isIOS)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.admin_panel_settings_outlined),
                    title: const Text('Manage OS App Permissions'),
                    subtitle: const Text('Review or revoke Camera / Microphone access anytime'),
                    trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                    onTap: openAppSettings,
                  ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('Clear Cached Local Audio'),
                  subtitle: const Text('Deletes temporary offline song cache to free storage'),
                  onTap: () async {
                    await c.clearTempCache();
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Temporary audio cache cleared')),
                      );
                    }
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.description_outlined),
                  title: const Text('Open-Source Licenses & Legal Notice'),
                  subtitle: const Text('Apache License 2.0 • Netizen Here Lab'),
                  onTap: () => showLicensePage(
                    context: context,
                    applicationName: 'ChorusHere',
                    applicationVersion: '1.1.0',
                    applicationLegalese: '© Netizen Here Lab • Apache License 2.0 • Local Private Use',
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

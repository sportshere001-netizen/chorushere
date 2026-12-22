import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/client_engine.dart';
import '../services/preferences_service.dart';

class SettingsScreen extends StatefulWidget {
  final PreferencesService prefs;
  final ClientEngine client;

  const SettingsScreen({super.key, required this.prefs, required this.client});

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
  Widget build(BuildContext context) {
    final p = widget.prefs;
    final c = widget.client;
    final cs = Theme.of(context).colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        // Appearance & Accessibility (Light/Dark + Elder Easy Mode)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Appearance & Accessibility', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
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
                  title: const Text('Easy Mode (Larger Text & Simple Labels)', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: const Text('Recommended for elders and quick one-tap operation'),
                  value: p.easyMode,
                  onChanged: p.setEasyMode,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _nameCtrl,
                  decoration: InputDecoration(
                    labelText: 'This Device Name',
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

        // Hardware, Battery & Thermal Safety Card
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Device Safety & Battery Guard', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.secondary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(c.isCharging ? Icons.battery_charging_full : Icons.battery_std, color: cs.secondary),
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
                const Text('Privacy & Permission Center', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                const Text(
                  'ChorusHere runs 100% offline. Zero internet servers, zero ads, zero analytics, and zero personal data collection.',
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
                    applicationVersion: '1.0.0',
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

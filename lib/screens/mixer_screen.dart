import 'package:flutter/material.dart';
import '../models/chorus_models.dart';
import '../services/client_engine.dart';

class MixerScreen extends StatelessWidget {
  final ClientEngine client;
  const MixerScreen({super.key, required this.client});

  @override
  Widget build(BuildContext context) {
    final m = client.mixer;
    final cs = Theme.of(context).colorScheme;
    const presets = ['Balanced', 'Deep Bass', 'Vocal Clarity', 'Warm Lounge', 'Party Boost'];

    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        // Primary Automatic Audio Sync Card (Zero Manual Hassle by Default)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.auto_awesome_rounded, color: cs.secondary),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Automatic Speaker & Bluetooth Sync',
                        style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                    Switch(
                      value: m.autoSyncEnabled,
                      onChanged: client.setAutoSyncEnabled,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.secondary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.speaker_group_outlined, size: 20, color: cs.secondary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Active Output: ${m.detectedOutputLabel}',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  m.autoSyncEnabled
                      ? 'Automatic mode is active. Bluetooth speakers, TVs, and wired devices are calibrated automatically with no manual setup needed.'
                      : 'Manual adjustment enabled. Fine-tune the offset below if your wireless speaker has a custom delay.',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurface.withValues(alpha: 0.72)),
                ),
                if (!m.autoSyncEnabled) ...[
                  const Divider(height: 24),
                  Text(
                    'Manual Sync Fine-Tune: ${m.btOffsetMs} ms',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  Slider(
                    min: -300,
                    max: 300,
                    divisions: 60,
                    value: m.btOffsetMs.toDouble(),
                    onChanged: (v) {
                      m.btOffsetMs = v.round();
                      client.applyMixerSettings();
                    },
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ActionChip(
                        label: const Text('Wired / Phone (0 ms)'),
                        onPressed: () {
                          m.btOffsetMs = 0;
                          client.applyMixerSettings();
                        },
                      ),
                      ActionChip(
                        label: const Text('Home Theater (+55 ms)'),
                        onPressed: () {
                          m.btOffsetMs = 55;
                          client.applyMixerSettings();
                        },
                      ),
                      ActionChip(
                        label: const Text('Bluetooth Speaker (+165 ms)'),
                        onPressed: () {
                          m.btOffsetMs = 165;
                          client.applyMixerSettings();
                        },
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Sound Presets & Equalizer
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Sound Presets & Equalizer', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: presets.map((p) {
                    final selected = m.presetName == p;
                    return ChoiceChip(
                      label: Text(p),
                      selected: selected,
                      onSelected: (_) => client.applyPreset(p),
                    );
                  }).toList(),
                ),
                const Divider(height: 28),
                _eqSlider('Bass (100 Hz)', m.bassDb, (v) {
                  m.presetName = 'Custom';
                  m.bassDb = v;
                  client.applyMixerSettings();
                }),
                _eqSlider('Mid / Vocals (1 kHz)', m.midDb, (v) {
                  m.presetName = 'Custom';
                  m.midDb = v;
                  client.applyMixerSettings();
                }),
                _eqSlider('Treble (7.5 kHz)', m.trebleDb, (v) {
                  m.presetName = 'Custom';
                  m.trebleDb = v;
                  client.applyMixerSettings();
                }),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Dynamic Audio Enhancer', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: const Text('Balances quiet & loud sounds smoothly without distortion'),
                  value: m.clarityEnhancer,
                  onChanged: (v) {
                    m.clarityEnhancer = v;
                    client.applyMixerSettings();
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // Stereo Speaker Placement
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Stereo Speaker Placement', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(
                  'Assign this device as Left, Right, or Full Stereo to create a real surround room.',
                  style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.7)),
                ),
                const SizedBox(height: 12),
                SegmentedButton<StereoMode>(
                  segments: const [
                    ButtonSegment(value: StereoMode.leftOnly, label: Text('Left Ch')),
                    ButtonSegment(value: StereoMode.stereo, label: Text('Full Stereo')),
                    ButtonSegment(value: StereoMode.rightOnly, label: Text('Right Ch')),
                  ],
                  selected: {m.stereoMode},
                  onSelectionChanged: (set) {
                    m.stereoMode = set.first;
                    client.applyMixerSettings();
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _eqSlider(String label, double value, ValueChanged<double> onChanged) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text('${value >= 0 ? "+" : ""}${value.toStringAsFixed(1)} dB'),
          ],
        ),
        Slider(min: -12, max: 12, divisions: 48, value: value, onChanged: onChanged),
      ],
    );
  }
}

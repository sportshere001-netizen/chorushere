import 'package:flutter/material.dart';

class GuideScreen extends StatelessWidget {
  const GuideScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        _guideCard(
          icon: Icons.wifi_tethering_rounded,
          title: 'Step 1: Zero-Internet Auto-Connect (No Disconnections)',
          steps: const [
            'On an Android Host phone, open Host Control and tap "Create 1-Tap Offline Room Hotspot" (or use your home Wi-Fi router).',
            'On every Guest Android phone, tap "Scan Host QR". ChorusHere automatically connects to the Host Wi-Fi Hotspot AND joins the room in one step.',
            'Built-in Offline Wi-Fi Lock keeps Android connected even when there is zero internet, so your phone will not switch back to mobile data.',
          ],
        ),
        const SizedBox(height: 14),
        _guideCard(
          icon: Icons.cast_connected_rounded,
          title: 'Step 2: Play Local Songs OR Any App (YouTube, Spotify, Browser)',
          steps: const [
            'Best for 50–100 devices: Tap "Add Songs" to select multiple local audio files. ChorusHere caches songs via healthy Relay devices so all 100 speakers play locally in exact sync with zero router overload.',
            'For YouTube, Spotify, Chrome, or Games: Tap "Broadcast All Device Audio", minimize ChorusHere, and use your phone or Windows PC normally while all connected devices play in sync.',
          ],
        ),
        const SizedBox(height: 14),
        _guideCard(
          icon: Icons.bluetooth_audio_rounded,
          title: 'Step 3: Automatic Bluetooth Soundbar & Wearable Sync',
          steps: const [
            'Pair any Bluetooth soundbar, speaker, earbuds, or smartwatch to any participating phone or laptop.',
            'ChorusHere immediately detects the Bluetooth device, notifies the Host screen, and dynamically aligns the entire room automatically.',
            'If a particular soundbar has a unique delay, the Host can nudge that single device\'s Sync slider right from the Connected Devices panel.',
          ],
        ),
        const SizedBox(height: 14),
        _guideCard(
          icon: Icons.tune_rounded,
          title: 'Step 4: Total Host Master Control',
          steps: const [
            'Use Master Volume, Mute All, and STOP ALL on the Host screen to command every connected speaker immediately.',
            'Under Connected Devices, control any individual speaker\'s volume, mute state, Left/Right stereo channel, mic permission, or disconnect it.',
          ],
        ),
        const SizedBox(height: 14),
        _guideCard(
          icon: Icons.health_and_safety_outlined,
          title: 'Step 5: Privacy, Consent & Battery Safety',
          steps: const [
            'Every device resource (Wi-Fi, Hotspot, System Audio, Bluetooth status, Camera, Mic) explains What, Why, and Where before requesting permission.',
            'Safe 85% Speaker Cap protects ears and phone speakers; devices below 25% battery automatically switch to Eco-Listener Mode.',
          ],
        ),
      ],
    );
  }

  Widget _guideCard({
    required IconData icon,
    required String title,
    required List<String> steps,
  }) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ...steps.asMap().entries.map(
              (e) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${e.key + 1}. ', style: const TextStyle(fontWeight: FontWeight.w700)),
                    Expanded(child: Text(e.value, style: const TextStyle(height: 1.4))),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

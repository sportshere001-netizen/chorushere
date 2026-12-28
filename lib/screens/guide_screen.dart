import 'package:flutter/material.dart';

class GuideScreen extends StatelessWidget {
  const GuideScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      children: [
        _card(
          cs,
          icon: Icons.looks_one_rounded,
          title: '1. Connect Devices to the Same Network',
          body:
              'Connect your Android phones and Windows PC to the same Wi-Fi router or Mobile Hotspot. '
              'If no Wi-Fi router is nearby, tap "Create 1-Tap Local Hotspot Room" on Android (keep Wi-Fi and Location ON) '
              'or use the "Open Hotspot Settings" button on Android or Windows.',
        ),
        _card(
          cs,
          icon: Icons.looks_two_rounded,
          title: '2. Join With QR Code or 6-Digit PIN',
          body:
              'Start a room in Host Studio, then tap QR / PIN. Guests can scan the QR code for an instant encrypted X25519 + ChaCha20-Poly1305 connection, '
              'or tap the discovered room name and enter the 6-digit PIN (Host taps Admit).',
        ),
        _card(
          cs,
          icon: Icons.graphic_eq_rounded,
          title: '3. Align Bluetooth Soundbars & Home Theaters',
          body:
              'Wireless codecs and soundbar processors add 150-300 ms of delay that varies by brand. '
              'Tap "Test Sync Click" on the Host, tap a device in Connected Devices to adjust Sync Trim until clicks align, '
              'then tap "Save Sync Trim" so ChorusHere remembers that speaker automatically.',
        ),
        _card(
          cs,
          icon: Icons.cast_connected_rounded,
          title: '4. Cast Audio & Live Intercom Limits',
          body:
              'Local playlist files provide the tightest synchronization across all speakers including the Host. '
              'During third-party Cast Audio, all connected guest devices sync dynamically, while OS rules prevent delaying the Host\'s own speaker '
              '(lower Host volume if echoing). On Android, DRM-protected apps may block audio capture. '
              'For Intercom, microphones open only when that device\'s own user taps Speak and always show a red LIVE banner.',
        ),
        _card(
          cs,
          icon: Icons.shield_outlined,
          title: '5. Privacy, Permissions & Honest Scope',
          body:
              'ChorusHere runs over your local network with zero external analytics or cloud servers. '
              'Android requires the INTERNET permission for local Wi-Fi sockets; Windows MSIX declares privateNetworkClientServer only. '
              'The optional 85% volume cap limits software gain spikes and is not a calibrated decibel safety guarantee.',
        ),
      ],
    );
  }

  Widget _card(
    ColorScheme cs, {
    required IconData icon,
    required String title,
    required String body,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CircleAvatar(
                backgroundColor: cs.primary.withValues(alpha: 0.14),
                child: Icon(icon, color: cs.primary, size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 6),
                    Text(body, style: const TextStyle(fontSize: 13.5, height: 1.42)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

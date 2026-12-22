import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/preferences_service.dart';
import 'chorus_logo.dart';

class TransparentPermissionHelper {
  static final Set<String> _sessionApprovedKeys = {};

  static Future<bool> requestWithExplanation({
    required BuildContext context,
    required String consentKey,
    required IconData icon,
    required String title,
    required String whatWeNeed,
    required String whyWeNeedIt,
    required String whereDataGoes,
    Permission? osPermission,
  }) async {
    final isMobile = Platform.isAndroid || Platform.isIOS;

    // On mobile, skip dialog only if user already approved AND OS permission is granted
    if (isMobile && osPermission != null) {
      final status = await osPermission.status;
      if (status.isGranted && _sessionApprovedKeys.contains(consentKey)) return true;
    } else if (_sessionApprovedKeys.contains(consentKey)) {
      return true;
    }

    if (!context.mounted) return false;

    final agreed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(
          children: [
            Icon(icon, color: Theme.of(ctx).colorScheme.primary, size: 28),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _infoBlock('What device resource we need', whatWeNeed),
            const SizedBox(height: 12),
            _infoBlock('Why it is needed', whyWeNeedIt),
            const SizedBox(height: 12),
            _infoBlock('Where your data goes', whereDataGoes),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Deny / Not Now'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('I Understand & Allow'),
          ),
        ],
      ),
    );

    if (agreed != true) return false;
    _sessionApprovedKeys.add(consentKey);

    if (isMobile && osPermission != null) {
      final result = await osPermission.request();
      return result.isGranted;
    }
    return true;
  }

  static Widget _infoBlock(String heading, String body) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(heading, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
        const SizedBox(height: 3),
        Text(body, style: const TextStyle(fontSize: 13, height: 1.35)),
      ],
    );
  }
}

class WelcomeConsentScreen extends StatelessWidget {
  final PreferencesService prefs;
  const WelcomeConsentScreen({super.key, required this.prefs});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              const Align(
                alignment: Alignment.centerLeft,
                child: ChorusHereLogo(size: 72),
              ),
              const SizedBox(height: 18),
              const Text(
                'Welcome to ChorusHere',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800, letterSpacing: -0.5),
              ),
              const SizedBox(height: 8),
              Text(
                'Turn phones, laptops, watches & speakers into one synchronized sound system — by Netizen Here Lab.',
                style: TextStyle(fontSize: 16, color: cs.onSurface.withValues(alpha: 0.72), height: 1.4),
              ),
              const SizedBox(height: 28),
              _trustRow(
                Icons.wifi_off_rounded,
                '100% Offline & Private',
                'Works over local Wi-Fi or Hotspot with zero internet. No servers, no accounts, no tracking.',
                cs,
              ),
              const SizedBox(height: 16),
              _trustRow(
                Icons.verified_user_outlined,
                'Explicit Permission Before Every Resource',
                'We explain what, why, and where before accessing your Wi-Fi network, system audio, camera, or microphone.',
                cs,
              ),
              const SizedBox(height: 16),
              _trustRow(
                Icons.health_and_safety_outlined,
                'Hardware, Hearing & Battery Safe',
                '85% safe speaker cap and automatic heat/battery shield keep every connected device protected.',
                cs,
              ),
              const Spacer(),
              ElevatedButton(
                onPressed: () => prefs.completeOnboarding(),
                child: const Text('I Agree — Start Using ChorusHere'),
              ),
              const SizedBox(height: 10),
              Center(
                child: Text(
                  'Open Source (Apache 2.0) • Local-Only Audio',
                  style: TextStyle(fontSize: 12, color: cs.onSurface.withValues(alpha: 0.55)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _trustRow(IconData icon, String title, String subtitle, ColorScheme cs) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon, color: cs.primary, size: 22),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
              const SizedBox(height: 2),
              Text(subtitle, style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.72))),
            ],
          ),
        ),
      ],
    );
  }
}

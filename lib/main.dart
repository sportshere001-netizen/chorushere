import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'screens/guide_screen.dart';
import 'screens/home_screen.dart';
import 'screens/mixer_screen.dart';
import 'screens/settings_screen.dart';
import 'services/app_logger.dart';
import 'services/client_engine.dart';
import 'services/host_engine.dart';
import 'services/native_bridge.dart';
import 'services/preferences_service.dart';
import 'theme/app_theme.dart';
import 'widgets/chorus_logo.dart';
import 'widgets/consent_widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  FlutterError.onError = (FlutterErrorDetails details) {
    AppLogger.error('FLUTTER', details.exceptionAsString());
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    AppLogger.error('RUNTIME', 'Unhandled platform error', error);
    return true;
  };

  MediaKit.ensureInitialized();
  NativeBridge.init();
  final prefs = PreferencesService();
  await prefs.load();
  runApp(ChorusHereApp(prefs: prefs));
}

class ChorusHereApp extends StatefulWidget {
  final PreferencesService prefs;
  const ChorusHereApp({super.key, required this.prefs});

  @override
  State<ChorusHereApp> createState() => _ChorusHereAppState();
}

class _ChorusHereAppState extends State<ChorusHereApp> {
  late final HostEngine host = HostEngine();
  late final ClientEngine client = ClientEngine(
    widget.prefs,
    ignoreHostInstanceId: host.hostInstanceId,
  );

  @override
  void initState() {
    super.initState();
    widget.prefs.addListener(_refresh);
    host.addListener(_refresh);
    client.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.prefs.removeListener(_refresh);
    host.removeListener(_refresh);
    client.removeListener(_refresh);
    host.stopRoom();
    client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ChorusHere — Netizen Here Lab',
      debugShowCheckedModeBanner: false,
      theme: ChorusTheme.lightTheme,
      darkTheme: ChorusTheme.darkTheme,
      themeMode: widget.prefs.themeMode,
      builder: (context, child) {
        final scale = widget.prefs.easyMode ? 1.18 : 1.0;
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        );
      },
      home: widget.prefs.onboardingDone
          ? _MainNavigationShell(prefs: widget.prefs, host: host, client: client)
          : WelcomeConsentScreen(prefs: widget.prefs),
    );
  }
}

class _MainNavigationShell extends StatefulWidget {
  final PreferencesService prefs;
  final HostEngine host;
  final ClientEngine client;

  const _MainNavigationShell({
    required this.prefs,
    required this.host,
    required this.client,
  });

  @override
  State<_MainNavigationShell> createState() => _MainNavigationShellState();
}

class _MainNavigationShellState extends State<_MainNavigationShell> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomeScreen(host: widget.host, client: widget.client, prefs: widget.prefs),
      MixerScreen(client: widget.client),
      const GuideScreen(),
      SettingsScreen(prefs: widget.prefs, client: widget.client, host: widget.host),
    ];

    const titles = ['ChorusHere', 'Audio Mixer', 'User Guide', 'Settings'];

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const ChorusHereLogo(size: 36),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(titles[_tabIndex]),
                if (_tabIndex == 0)
                  Text(
                    'by Netizen Here Lab',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
              ],
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Switch Light / Dark Mode',
            icon: Icon(
              Theme.of(context).brightness == Brightness.dark
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
            ),
            onPressed: () {
              final next = Theme.of(context).brightness == Brightness.dark
                  ? ThemeMode.light
                  : ThemeMode.dark;
              widget.prefs.setThemeMode(next);
            },
          ),
        ],
      ),
      body: IndexedStack(index: _tabIndex, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home_rounded), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.tune_outlined), selectedIcon: Icon(Icons.tune_rounded), label: 'Mixer'),
          NavigationDestination(icon: Icon(Icons.menu_book_outlined), selectedIcon: Icon(Icons.menu_book_rounded), label: 'Guide'),
          NavigationDestination(icon: Icon(Icons.settings_outlined), selectedIcon: Icon(Icons.settings_rounded), label: 'Settings'),
        ],
      ),
    );
  }
}

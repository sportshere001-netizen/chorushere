import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PreferencesService extends ChangeNotifier {
  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();

  ThemeMode themeMode = ThemeMode.system;
  bool easyMode = false; // Larger text + simplified elder-friendly labels
  bool onboardingDone = false;
  bool safeVolumeGuard = true; // 85% hardware & hearing protection ON by default
  bool ecoBatteryGuard = true; // Thermal & battery drain shield ON by default
  bool allowRelaySharing = true; // Helps distribute load across 50-100 devices
  String deviceName = 'My Speaker';

  Future<void> load() async {
    final themeIndex = await _prefs.getInt('themeMode') ?? 0;
    themeMode = ThemeMode.values[themeIndex.clamp(0, 2)];
    easyMode = await _prefs.getBool('easyMode') ?? false;
    onboardingDone = await _prefs.getBool('onboardingDone') ?? false;
    safeVolumeGuard = await _prefs.getBool('safeVolumeGuard') ?? true;
    ecoBatteryGuard = await _prefs.getBool('ecoBatteryGuard') ?? true;
    allowRelaySharing = await _prefs.getBool('allowRelaySharing') ?? true;
    deviceName = await _prefs.getString('deviceName') ?? 'My Speaker';
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    await _prefs.setInt('themeMode', mode.index);
    notifyListeners();
  }

  Future<void> setEasyMode(bool value) async {
    easyMode = value;
    await _prefs.setBool('easyMode', value);
    notifyListeners();
  }

  Future<void> completeOnboarding() async {
    onboardingDone = true;
    await _prefs.setBool('onboardingDone', true);
    notifyListeners();
  }

  Future<void> setSafeVolumeGuard(bool value) async {
    safeVolumeGuard = value;
    await _prefs.setBool('safeVolumeGuard', value);
    notifyListeners();
  }

  Future<void> setEcoBatteryGuard(bool value) async {
    ecoBatteryGuard = value;
    await _prefs.setBool('ecoBatteryGuard', value);
    notifyListeners();
  }

  Future<void> setAllowRelaySharing(bool value) async {
    allowRelaySharing = value;
    await _prefs.setBool('allowRelaySharing', value);
    notifyListeners();
  }

  Future<void> setDeviceName(String name) async {
    deviceName = name.trim().isEmpty ? 'My Speaker' : name.trim();
    await _prefs.setString('deviceName', deviceName);
    notifyListeners();
  }
}

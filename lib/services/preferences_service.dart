import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PreferencesService extends ChangeNotifier {
  ThemeMode themeMode = ThemeMode.system;
  bool easyMode = false;
  bool onboardingDone = false;
  bool safeVolumeGuard = true;
  bool ecoBatteryGuard = true;
  bool allowRelaySharing = true;
  String deviceName = Platform.isWindows ? 'Windows PC' : 'Mobile Speaker';

  // Saved per-output-device calibrated latency offsets (e.g., "JBL Soundbar" -> 235 ms)
  final Map<String, int> _calibratedOffsetsMs = {};

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final modeIdx = prefs.getInt('themeMode') ?? 0;
    themeMode = ThemeMode.values[modeIdx.clamp(0, 2)];
    easyMode = prefs.getBool('easyMode') ?? false;
    onboardingDone = prefs.getBool('onboardingDone') ?? false;
    safeVolumeGuard = prefs.getBool('safeVolumeGuard') ?? true;
    ecoBatteryGuard = prefs.getBool('ecoBatteryGuard') ?? true;
    allowRelaySharing = prefs.getBool('allowRelaySharing') ?? true;
    deviceName = prefs.getString('deviceName') ??
        (Platform.isWindows ? 'Windows PC' : 'Mobile Speaker');

    final rawOffsets = prefs.getString('calibratedOffsetsMs');
    if (rawOffsets != null && rawOffsets.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawOffsets) as Map<String, dynamic>;
        _calibratedOffsetsMs.clear();
        for (final entry in decoded.entries) {
          final v = (entry.value as num?)?.toInt();
          if (v != null) _calibratedOffsetsMs[entry.key] = v.clamp(-250, 500);
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  int? getCalibratedOffsetMs(String outputName) {
    final key = outputName.trim().toLowerCase();
    if (key.isEmpty) return null;
    return _calibratedOffsetsMs[key];
  }

  Future<void> saveCalibratedOffsetMs(String outputName, int offsetMs) async {
    final key = outputName.trim().toLowerCase();
    if (key.isEmpty) return;
    _calibratedOffsetsMs[key] = offsetMs.clamp(-250, 500);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('calibratedOffsetsMs', jsonEncode(_calibratedOffsetsMs));
    notifyListeners();
  }

  Future<void> clearCalibratedOffsetMs(String outputName) async {
    final key = outputName.trim().toLowerCase();
    if (_calibratedOffsetsMs.remove(key) != null) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('calibratedOffsetsMs', jsonEncode(_calibratedOffsetsMs));
      notifyListeners();
    }
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('themeMode', mode.index);
    notifyListeners();
  }

  Future<void> setEasyMode(bool value) async {
    easyMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('easyMode', value);
    notifyListeners();
  }

  Future<void> completeOnboarding() async {
    onboardingDone = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('onboardingDone', true);
    notifyListeners();
  }

  Future<void> setSafeVolumeGuard(bool value) async {
    safeVolumeGuard = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('safeVolumeGuard', value);
    notifyListeners();
  }

  Future<void> setEcoBatteryGuard(bool value) async {
    ecoBatteryGuard = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('ecoBatteryGuard', value);
    notifyListeners();
  }

  Future<void> setAllowRelaySharing(bool value) async {
    allowRelaySharing = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('allowRelaySharing', value);
    notifyListeners();
  }

  Future<void> setDeviceName(String name) async {
    if (name.trim().isEmpty) return;
    deviceName = name.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('deviceName', deviceName);
    notifyListeners();
  }
}

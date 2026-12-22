import 'dart:io';
import 'package:image/image.dart';

void main() {
  const size = 1024;
  const cx = 512;
  const cy = 512;
  final img = Image(width: size, height: size);

  final bg = ColorRgba8(24, 20, 17, 255);
  final surface = ColorRgba8(38, 32, 28, 255);
  final gold = ColorRgba8(224, 164, 99, 255);
  final terracotta = ColorRgba8(181, 101, 59, 255);
  final ivory = ColorRgba8(245, 239, 230, 255);

  fill(img, color: bg);
  fillCircle(img, x: cx, y: cy, radius: 468, color: surface);

  for (int r = 395; r <= 412; r++) {
    drawCircle(img, x: cx, y: cy, radius: r, color: terracotta);
  }
  for (int r = 325; r <= 340; r++) {
    drawCircle(img, x: cx, y: cy, radius: r, color: gold);
  }

  fillRect(img, x1: 355, y1: 330, x2: 415, y2: 694, color: ivory);
  fillRect(img, x1: 609, y1: 330, x2: 669, y2: 694, color: ivory);
  fillRect(img, x1: 415, y1: 484, x2: 609, y2: 540, color: gold);
  fillCircle(img, x: cx, y: cy, radius: 46, color: terracotta);
  fillCircle(img, x: cx, y: cy, radius: 22, color: ivory);

  for (int i = -2; i <= 2; i++) {
    final x = cx + (i * 44);
    final h = 28 - (i.abs() * 6);
    fillRect(img, x1: x - 6, y1: 235 - h, x2: x + 6, y2: 235 + h, color: gold);
    fillRect(img, x1: x - 6, y1: 789 - h, x2: x + 6, y2: 789 + h, color: gold);
  }

  // 1. Store / Asset Logo
  Directory('assets').createSync(recursive: true);
  File('assets/logo.png').writeAsBytesSync(encodePng(img));

  // 2. Android Launcher Icons
  const androidIcons = {
    'android/app/src/main/res/mipmap-mdpi/ic_launcher.png': 48,
    'android/app/src/main/res/mipmap-hdpi/ic_launcher.png': 72,
    'android/app/src/main/res/mipmap-xhdpi/ic_launcher.png': 96,
    'android/app/src/main/res/mipmap-xxhdpi/ic_launcher.png': 144,
    'android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png': 192,
  };
  for (final entry in androidIcons.entries) {
    final f = File(entry.key);
    f.parent.createSync(recursive: true);
    final resized = copyResize(img, width: entry.value, height: entry.value, interpolation: Interpolation.average);
    f.writeAsBytesSync(encodePng(resized));
  }
  final anyDpi = Directory('android/app/src/main/res/mipmap-anydpi-v26');
  if (anyDpi.existsSync()) anyDpi.deleteSync(recursive: true);

  // 3. Windows EXE & Taskbar Icon
  final winIcon = File('windows/runner/resources/app_icon.ico');
  winIcon.parent.createSync(recursive: true);
  final ico256 = copyResize(img, width: 256, height: 256, interpolation: Interpolation.average);
  winIcon.writeAsBytesSync(encodeIco(ico256));

  // 4. Automatically update every macOS & iOS AppIcon PNG at its exact original pixel size
  int appleUpdated = 0;
  for (final dirPath in [
    'ios/Runner/Assets.xcassets/AppIcon.appiconset',
    'macos/Runner/Assets.xcassets/AppIcon.appiconset',
  ]) {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) continue;
    for (final entity in dir.listSync()) {
      if (entity is File && entity.path.toLowerCase().endsWith('.png')) {
        final existing = decodePng(entity.readAsBytesSync());
        if (existing != null) {
          final resized = copyResize(
            img,
            width: existing.width,
            height: existing.height,
            interpolation: Interpolation.average,
          );
          entity.writeAsBytesSync(encodePng(resized));
          appleUpdated++;
        }
      }
    }
  }

  stdout.writeln(
    'SUCCESS: Updated Android, Windows, and $appleUpdated macOS/iOS AppIcon PNGs!',
  );
}

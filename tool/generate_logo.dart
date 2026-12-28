import 'dart:io';
import 'dart:math';
import 'package:image/image.dart';

void main() {
  const size = 1024;
  const cx = 512;
  const cy = 512;
  final img = Image(width: size, height: size);

  // Warm Espresso Obsidian Background
  final bg = ColorRgba8(24, 20, 17, 255);
  final surface = ColorRgba8(38, 32, 28, 255);
  final gold = ColorRgba8(224, 164, 99, 255);
  final terracotta = ColorRgba8(181, 101, 59, 255);
  final ivory = ColorRgba8(245, 239, 230, 255);

  fill(img, color: bg);
  fillCircle(img, x: cx, y: cy, radius: 468, color: surface);

  // Outer Synchronized Acoustic Rings
  for (int r = 395; r <= 412; r++) {
    drawCircle(img, x: cx, y: cy, radius: r, color: terracotta);
  }
  for (int r = 325; r <= 340; r++) {
    drawCircle(img, x: cx, y: cy, radius: r, color: gold);
  }

  // Twin Synchronized Speaker Pillars + Central Bridge ("H" for ChorusHere)
  fillRect(img, x1: 355, y1: 330, x2: 415, y2: 694, color: ivory);
  fillRect(img, x1: 609, y1: 330, x2: 669, y2: 694, color: ivory);
  fillRect(img, x1: 415, y1: 484, x2: 609, y2: 540, color: gold);

  // Central Harmonic Pulse Dot
  fillCircle(img, x: cx, y: cy, radius: 46, color: terracotta);
  fillCircle(img, x: cx, y: cy, radius: 22, color: ivory);

  // Subtle top & bottom acoustic wave ticks
  for (int i = -2; i <= 2; i++) {
    final x = cx + (i * 44);
    final h = 28 - (i.abs() * 6);
    fillRect(img, x1: x - 6, y1: 235 - h, x2: x + 6, y2: 235 + h, color: gold);
    fillRect(img, x1: x - 6, y1: 789 - h, x2: x + 6, y2: 789 + h, color: gold);
  }

  Directory('assets').createSync(recursive: true);
  File('assets/logo.png').writeAsBytesSync(encodePng(img));
  stdout.writeln('Generated 1024x1024 original logo at assets/logo.png (${max(1, File('assets/logo.png').lengthSync() ~/ 1024)} KB)');
}
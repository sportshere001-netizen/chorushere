import 'package:chorushere/models/chorus_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChorusHere Core Verification Tests', () {
    test('QR Deep-Link URI encodes and decodes cleanly for built-in & 3rd-party scanners', () {
      final original = QrRoomPayload(
        hostName: 'Family Hall',
        ip: '192.168.1.42',
        port: 8765,
        pin: 'A7K9',
      );
      final encoded = original.encode();
      expect(encoded, startsWith('chorushere://join?'));

      final decoded = QrRoomPayload.decode(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.hostName, 'Family Hall');
      expect(decoded.ip, '192.168.1.42');
      expect(decoded.port, 8765);
      expect(decoded.pin, 'A7K9');
    });

    test('QR decoder rejects non-ChorusHere QR codes safely', () {
      expect(QrRoomPayload.decode('https://example.com'), isNull);
      expect(QrRoomPayload.decode('{"app":"OtherApp"}'), isNull);
    });

    test('Load-Balancing Health Score prioritizes plugged-in Desktop over low-battery phone', () {
      final desktop = ConnectedPeer(
        id: '1',
        name: 'Windows PC',
        platform: 'WINDOWS',
        batteryLevel: 100,
        isCharging: true,
        canRelay: true,
      );
      final lowPhone = ConnectedPeer(
        id: '2',
        name: 'Old Phone',
        platform: 'ANDROID',
        batteryLevel: 18,
        isCharging: false,
        canRelay: false,
      );
      expect(desktop.healthScore, greaterThan(lowPhone.healthScore));
    });

    test('Audio Mixer generates valid libmpv EQ, Enhancer, and Left/Right Pan filters', () {
      final mixer = MixerSettings(
        bassDb: 6.0,
        midDb: 2.0,
        trebleDb: 4.0,
        clarityEnhancer: true,
        stereoMode: StereoMode.leftOnly,
      );
      final chain = mixer.buildMpvFilterChain();
      expect(chain, contains('equalizer=f=100'));
      expect(chain, contains('acompressor'));
      expect(chain, contains('pan=stereo|c0=c0|c1=c0'));
    });
  });
}

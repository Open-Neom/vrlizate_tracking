import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vrlizate_joystick/vrlizate_joystick.dart';
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void _drawRing({
  required Uint8List rgba,
  required int width,
  required int height,
  required double cx,
  required double cy,
  required double outerRadiusPx,
  required double innerRadiusPx,
  required int r,
  required int g,
  required int b,
  double yScale = 1.0,
}) {
  final minX = math.max(0, (cx - outerRadiusPx - 2).floor());
  final maxX = math.min(width - 1, (cx + outerRadiusPx + 2).ceil());
  final minY = math.max(0, (cy - outerRadiusPx * yScale - 2).floor());
  final maxY = math.min(height - 1, (cy + outerRadiusPx * yScale + 2).ceil());

  for (var y = minY; y <= maxY; y++) {
    for (var x = minX; x <= maxX; x++) {
      final dx = x - cx;
      final dy = (y - cy) / yScale;
      final dist = math.sqrt(dx * dx + dy * dy);
      if (dist <= outerRadiusPx && dist >= innerRadiusPx) {
        final idx = (y * width + x) * 4;
        rgba[idx] = r;
        rgba[idx + 1] = g;
        rgba[idx + 2] = b;
        rgba[idx + 3] = 255;
      }
    }
  }
}

void main() {
  group('VrRgbRingControllerTracker (KS31 Optical Inter-Controller Distance)', () {
    test('measures accurate 3D separation between two illuminated KS31 RGB rings and feeds mapper', () {
      const width = 320;
      const height = 240;
      const fovDeg = 68.0;
      final fx = (width * 0.5) / math.tan((fovDeg * math.pi / 180.0) * 0.5);
      const depthMeters = 0.50; // Controllers held 50 cm in front of visor
      const trueSeparationMeters = 0.36; // 36 cm apart

      final ringDiamPx =
          (fx * VrKs31StandardSpec.rgbStickRingOuterDiameterMeters) /
          depthMeters;
      final outerR = ringDiamPx * 0.5;
      final innerR = outerR * 0.62;
      final halfSepPx = (fx * (trueSeparationMeters * 0.5)) / depthMeters;

      // Dark room background with a bright neutral white ceiling lamp (must be ignored!)
      final rgba = Uint8List(width * height * 4);
      for (var i = 0; i < width * height; i++) {
        rgba[i * 4] = 18;
        rgba[i * 4 + 1] = 20;
        rgba[i * 4 + 2] = 24;
        rgba[i * 4 + 3] = 255;
      }
      // Neutral white lamp (high brightness, zero saturation -> rejected!)
      for (var y = 10; y < 32; y++) {
        for (var x = 145; x < 175; x++) {
          final idx = (y * width + x) * 4;
          rgba[idx] = 252;
          rgba[idx + 1] = 250;
          rgba[idx + 2] = 248;
        }
      }

      // Left KS31 RGB LED ring (bright coral/orange-red glow) & Right KS31 RGB LED ring (tilted 35°)
      _drawRing(
        rgba: rgba,
        width: width,
        height: height,
        cx: width * 0.5 - halfSepPx,
        cy: height * 0.55,
        outerRadiusPx: outerR,
        innerRadiusPx: innerR,
        r: 255,
        g: 75,
        b: 35,
      );
      _drawRing(
        rgba: rgba,
        width: width,
        height: height,
        cx: width * 0.5 + halfSepPx,
        cy: height * 0.55,
        outerRadiusPx: outerR,
        innerRadiusPx: innerR,
        r: 255,
        g: 95,
        b: 25,
        yScale: 0.78, // Perspective tilt foreshortening -> major axis stays accurate!
      );

      final tracker = VrRgbRingControllerTracker(
        horizontalFovDegrees: fovDeg,
      );
      final now = DateTime(2026, 12, 18, 15, 0, 0);
      final result = tracker.processRgbaFrame(
        rgbaBytes: rgba,
        width: width,
        height: height,
        timestamp: now,
      );

      expect(result.hasBothControllers, isTrue);
      expect(result.leftRing!.depthMeters, closeTo(depthMeters, 0.08));
      expect(result.rightRing!.depthMeters, closeTo(depthMeters, 0.08));
      expect(result.leftRing!.hollowCenterScore, greaterThan(0.7));
      expect(result.rightRing!.hollowCenterScore, greaterThan(0.7));
      expect(
        result.interControllerDistanceMeters!,
        closeTo(trueSeparationMeters, 0.05),
      );
      expect(result.confidence, greaterThan(0.65));

      // Verify direct fusion into VrMiniControllerMapper / VrDualHandImuFusion.
      final mapper = VrMiniControllerMapper(clock: () => now);
      expect(result.applyToMapper(mapper), isTrue);
      expect(
        mapper.dualHandState.distanceSource,
        VrControllerDistanceSource.opticalRgbRing,
      );
      expect(
        mapper.dualHandState.interControllerDistanceMeters,
        closeTo(trueSeparationMeters, 0.05),
      );
    });

    test('handles single visible controller ring gracefully without inventing separation', () {
      const width = 200;
      const height = 150;
      final rgba = Uint8List(width * height * 4);
      _drawRing(
        rgba: rgba,
        width: width,
        height: height,
        cx: 150,
        cy: 80,
        outerRadiusPx: 9,
        innerRadiusPx: 5.5,
        r: 20,
        g: 230,
        b: 255,
      );

      final tracker = VrRgbRingControllerTracker();
      final result = tracker.processRgbaFrame(
        rgbaBytes: rgba,
        width: width,
        height: height,
      );

      expect(result.hasBothControllers, isFalse);
      expect(result.rightRing, isNotNull);
      expect(result.leftRing, isNull);
      expect(result.interControllerDistanceMeters, isNull);
    });
  });
}

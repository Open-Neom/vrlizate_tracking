import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void main() {
  group('VrCameraFovProfile (Fisheye / Ultra-Wide hardware verification)', () {
    test('detects Samsung Galaxy S25 Ultra 0.6x Ultra-Wide / Fisheye lens', () {
      final profile = VrCameraFovProfile.fromCameraDevices([
        {
          'id': '0',
          'lensFacing': 'back',
          'estimatedHorizontalFovDeg': 78.0,
          'minZoomRatio': 0.6,
          'maxZoomRatio': 100.0,
          'isUltraWideOrFisheye': false,
        },
        {
          'id': '1',
          'lensFacing': 'front',
          'estimatedHorizontalFovDeg': 80.0,
          'minZoomRatio': 1.0,
          'maxZoomRatio': 4.0,
        },
      ]);

      expect(profile.verifiedFromHardware, isTrue);
      expect(profile.hasUltraWideFisheye, isTrue);
      expect(profile.horizontalFovDeg, greaterThan(100.0));
      expect(profile.badgeLabel, contains('Fisheye / Ultra-Wide'));
      expect(profile.badgeLabel, contains('0.6x'));
    });

    test('reports standard non-fisheye phone honestly without inflating FOV', () {
      final profile = VrCameraFovProfile.fromCameraDevices([
        {
          'id': '0',
          'lensFacing': 'back',
          'estimatedHorizontalFovDeg': 71.0,
          'minZoomRatio': 1.0,
          'maxZoomRatio': 8.0,
          'isUltraWideOrFisheye': false,
        },
      ]);

      expect(profile.verifiedFromHardware, isTrue);
      expect(profile.hasUltraWideFisheye, isFalse);
      expect(profile.horizontalFovDeg, closeTo(71.0, 0.5));
      expect(profile.badgeLabel, contains('Lente Estándar 71°'));
    });
  });

  group('VrDualDeviceHandFusionEngine (Visor vs 2D Joystick comparison)', () {
    test('compares Visor Fisheye vs 2D Joystick hand positions in real time and fuses both hands', () {
      final fisheye = const VrCameraFovProfile(
        horizontalFovDeg: 120.0,
        verticalFovDeg: 90.0,
        minZoomRatio: 0.6,
        maxZoomRatio: 100.0,
        hasUltraWideFisheye: true,
        verifiedFromHardware: true,
      );
      final engine = VrDualDeviceHandFusionEngine(initialVisorProfile: fisheye);

      engine.updateVisorObservation(
        timestampMicros: 100000,
        leftUv: vm.Vector2(0.28, 0.48),
        leftConfidence: 0.80,
        rightUv: vm.Vector2(0.68, 0.45),
        rightConfidence: 0.86,
        rightPinchStrength: 0.90,
        measuredDepthMeters: 0.55,
      );
      engine.updateJoystickObservation(
        timestampMicros: 110000,
        handUv: vm.Vector2(0.84, 0.30),
        confidence: 0.72,
        cameraRole: 'front_upper',
        acousticRangeMeters: 0.58,
      );

      final snap = engine.sampleFusedHands(nowMicros: 120000);
      expect(snap, isNotNull);
      expect(snap!.left, isNotNull);
      expect(snap.right, isNotNull);
      expect(snap.right!.isPinching, isTrue);
      expect(snap.sourceLabel, contains('Fusión Visor Fisheye + Joystick 2D'));

      final comp = engine.latestComparison;
      expect(comp, isNotNull);
      expect(comp!.activeFusionMode, 'fusion_2d');
      expect(comp.visorSeesLeft, isTrue);
      expect(comp.visorSeesRight, isTrue);
      expect(comp.joystickSeesHand, isTrue);
      expect(comp.agreementPercent, isNotNull);
      expect(comp.agreementPercent!, greaterThan(35));
      expect(comp.summaryBadge, contains('Coincidencia'));
    });

    test('falls back cleanly to 2D Joystick camera when hand leaves Visor FOV', () {
      final engine = VrDualDeviceHandFusionEngine();
      engine.updateJoystickObservation(
        timestampMicros: 200000,
        handUv: vm.Vector2(0.60, 0.45),
        confidence: 0.65,
        cameraRole: 'front_upper',
      );
      final snap = engine.sampleFusedHands(nowMicros: 220000);
      expect(snap, isNotNull);
      expect(snap!.right, isNotNull);
      expect(snap.sourceLabel, 'Cámara Joystick 2D');
      expect(engine.latestComparison!.activeFusionMode, 'joystick_only');
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, VrHandLandmarks21;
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

  group('VrSpatialTrackingService auto hand-landmarker lease & clock sync', () {
    test(
      'auto lease enables 21-pt MediaPipe tracking, respects explicit OFF, and keeps hands fresh across clocks',
      () {
        var nowUs = 5000000;
        final service = VrSpatialTrackingService(
          observeLifecycle: false,
          monotonicMicroseconds: () => nowUs,
        );
        addTearDown(service.dispose);

        var notifications = 0;
        service.addListener(() => notifications++);

        expect(service.handLandmarkerEnabled, isFalse);
        service.acquireAutoHandLandmarkerLease();
        expect(service.handLandmarkerEnabled, isTrue);
        expect(service.shouldRunVisorImageStream, isTrue);
        expect(notifications, greaterThanOrEqualTo(1));

        // Simulate MediaPipe hand arriving with a completely different timestamp
        // domain (e.g. visualTracking internal Stopwatch vs service clock).
        final lm = List<vm.Vector3>.generate(
          21,
          (i) => vm.Vector3(0.55 + i * 0.002, 0.42 - i * 0.002, 0.0),
        );
        // Bring thumb tip (4) and index tip (8) together for a clean pinch.
        lm[0] = vm.Vector3(0.55, 0.56, 0.0);
        lm[9] = vm.Vector3(0.55, 0.36, 0.0);
        lm[4] = vm.Vector3(0.56, 0.34, 0.0);
        lm[8] = vm.Vector3(0.565, 0.342, 0.0);
        service.visualTracking.onHandsDetected?.call([
          VrHandLandmarks21(
            hand: ControllerHand.right,
            landmarks: lm,
            confidence: 0.92,
            timestampMicros: 1234, // different clock domain!
          ),
        ], 1234);

        final sampled = service.sampleTrackedHands();
        expect(sampled, isNotNull);
        expect(sampled!.right, isNotNull);
        expect(sampled.right!.isPinching, isTrue);
        expect(sampled.right!.landmarks21Normalized?.length, 21);

        // Explicit user toggle OFF suppresses auto lease.
        service.setHandLandmarkerEnabled(false);
        expect(service.handLandmarkerEnabled, isFalse);

        // Releasing auto lease keeps it off; toggling ON re-enables cleanly.
        service.releaseAutoHandLandmarkerLease();
        expect(service.handLandmarkerEnabled, isFalse);
        service.setHandLandmarkerEnabled(true);
        expect(service.handLandmarkerEnabled, isTrue);
      },
    );
  });
}

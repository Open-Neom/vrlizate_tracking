import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, VrHandLandmarks21, VrHandPosture, VrPinchFinger;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void main() {
  test('only visor samples with actual landmarks are tagged as 21 points', () {
    final engine = VrDualDeviceHandFusionEngine();
    engine.updateVisorLandmarkedHands(timestampMicros: 100000, hands: []);
    // The coarse fallback is admitted after 600 ms. The previous ML request
    // is still inside the fusion window but supplied no joints for this hand.
    engine.updateVisorObservation(
      timestampMicros: 710000,
      rightUv: vm.Vector2(.55, .44),
      rightConfidence: .80,
    );
    final hand = engine.sampleFusedHands(nowMicros: 711000)!;
    expect(hand.right!.landmarks21Normalized, isNull);
    expect(hand.sourceLabel, isNot(contains('21 pts')));
    expect(engine.latestComparison!.activeFusionMode, 'visor_only');
  });

  test('delayed Camera2 inference cannot renew a frozen visor-only pointer', () {
    var now = 1000000;
    final service = VrSpatialTrackingService(
      observeLifecycle: false,
      monotonicMicroseconds: () => now,
    );
    addTearDown(service.dispose);
    service.setHandLandmarkerEnabled(true);
    final result = {
      'status': 'ok',
      'handsStatus': 'ok',
      'hands': [
        {
          'handedness': 'right',
          'score': .96,
          'landmarks': List.generate(
            21,
            (i) => {'x': .48 + (i % 4) * .02, 'y': .42 + i * .005, 'z': 0.0},
          ),
        },
      ],
    };
    service.visualTracking.acceptResultForTesting(result, sampledAtUs: 960000);
    final active = service.sampleTrackedHands()!;
    expect(active.right!.captureTimestampMicros, 960000);
    expect(active.sourceLabel, contains('21 pts'));
    expect(active.timestampMicros - active.right!.captureTimestampMicros!, 40000);

    now += 350000;
    // A new result, but the camera image itself is already 250 ms old.
    service.visualTracking.acceptResultForTesting(result, sampledAtUs: 1100000);
    final delayed = service.sampleTrackedHands()!;
    expect(delayed.right!.captureTimestampMicros, 1100000);
    expect(delayed.timestampMicros - delayed.right!.captureTimestampMicros!, 250000);

    service.visualTracking.acceptResultForTesting(result, sampledAtUs: now - 25000);
    final recovered = service.sampleTrackedHands()!;
    expect(recovered.timestampMicros - recovered.right!.captureTimestampMicros!, 25000);
    now += 760000;
    expect(service.sampleTrackedHands(), isNull);
  });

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

    test('pointing survives thumb-middle contact in either hand', () {
      // MediaPipe pointing_up reference, image and metric positions.
      final imagePoints = <vm.Vector3>[
        vm.Vector3(0.47923622, 0.7426044, 2.3221878e-07),
        vm.Vector3(0.5403745, 0.66178805, -0.044572093),
        vm.Vector3(0.5774534, 0.5608346, -0.07581605),
        vm.Vector3(0.52648556, 0.50247055, -0.105467044),
        vm.Vector3(0.44289914, 0.49489295, -0.13422011),
        vm.Vector3(0.4728853, 0.43925008, -0.058122505),
        vm.Vector3(0.4803168, 0.32889345, -0.101187326),
        vm.Vector3(0.48436823, 0.25876504, -0.12840955),
        vm.Vector3(0.47388697, 0.19592366, -0.15085006),
        vm.Vector3(0.39129356, 0.47211456, -0.06835801),
        vm.Vector3(0.41798547, 0.42218646, -0.12954563),
        vm.Vector3(0.45758423, 0.5232461, -0.14131334),
        vm.Vector3(0.45100626, 0.5554065, -0.13883406),
        vm.Vector3(0.33133638, 0.51777464, -0.08227023),
        vm.Vector3(0.35698116, 0.48688585, -0.14713185),
        vm.Vector3(0.40754414, 0.57370347, -0.12981415),
        vm.Vector3(0.40011865, 0.5930706, -0.10554546),
        vm.Vector3(0.2783401, 0.5735568, -0.09971398),
        vm.Vector3(0.30884498, 0.5394487, -0.14033116),
        vm.Vector3(0.35470563, 0.5917965, -0.11820527),
        vm.Vector3(0.34865493, 0.61057556, -0.09509217),
      ];

      final worldPoints = <vm.Vector3>[
        vm.Vector3(0.016918864, 0.08634466, 0.035783045),
        vm.Vector3(0.04193685, 0.056667875, 0.019453367),
        vm.Vector3(0.050382353, 0.031786427, 0.0023380776),
        vm.Vector3(0.043284662, 0.008976387, -0.02496663),
        vm.Vector3(0.016010094, 0.004991216, -0.036876947),
        vm.Vector3(0.02450771, -0.013496464, 0.0041254223),
        vm.Vector3(0.024783865, -0.041331705, -0.0028748964),
        vm.Vector3(0.025917178, -0.06191107, -0.010242647),
        vm.Vector3(0.023101516, -0.07967696, -0.03152665),
        vm.Vector3(0.0006629339, -0.0060150283, 0.004906766),
        vm.Vector3(0.0077093104, -0.017035034, -0.029702934),
        vm.Vector3(0.017517095, 0.008997183, -0.03692814),
        vm.Vector3(0.0145079205, 0.017461296, -0.011290487),
        vm.Vector3(-0.018095909, 0.006112392, -0.0027157406),
        vm.Vector3(-0.010212201, 0.0052777785, -0.034659054),
        vm.Vector3(0.0043836404, 0.028383566, -0.03296758),
        vm.Vector3(0.003886811, 0.036054, -0.0074628904),
        vm.Vector3(-0.03178849, 0.029854178, -0.008874044),
        vm.Vector3(-0.02403016, 0.021497255, -0.027618393),
        vm.Vector3(-0.008522437, 0.031886857, -0.032367583),
        vm.Vector3(-0.012865841, 0.038687646, -0.017172804),
      ];
      for (final side in ControllerHand.values) {
        final engine = VrDualDeviceHandFusionEngine();
        engine.updateVisorLandmarkedHands(timestampMicros: 100000, hands: [
          VrHandLandmarks21(hand: side, landmarks: imagePoints,
              worldLandmarks: worldPoints, confidence: 0.96, timestampMicros: 100000),
        ]);
        final snapshot = engine.sampleFusedHands(nowMicros: 100010)!;
        final hand = (side == ControllerHand.left ? snapshot.left : snapshot.right)!;
        expect(hand.activePinchFinger, VrPinchFinger.middleFinger);
        expect(hand.posture, VrHandPosture.pointing);
        expect(hand.fingerPinchStrengths[VrPinchFinger.indexFinger], lessThan(.5));
        if (side == ControllerHand.right) {
          final closed = engine.sampleFusedHands(nowMicros: 100020, externalPinchStrength: .95)!;
          expect(closed.right!.posture, VrHandPosture.pinch);
        }
      }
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

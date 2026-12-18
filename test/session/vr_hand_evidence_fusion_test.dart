import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show VrPinchFinger;
import 'package:vrlizate_scene/vrlizate_scene.dart'
    show VrTrackedHandSample, VrTrackedHandsSnapshot;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void main() {
  const t = 2000000;
  late VrDualDeviceHandFusionEngine engine;
  setUp(() => engine = VrDualDeviceHandFusionEngine());

  void visor(int stamp) => engine.updateVisorObservation(
    timestampMicros: stamp,
    rightUv: vm.Vector2(.50, .50),
    rightConfidence: .95,
    measuredDepthMeters: .56,
  );

  void faro(int now, int capture, {double pinch = .98, bool? indexExtended}) {
    engine.updateDesktopBeaconHands(
      VrTrackedHandsSnapshot(
        timestampMicros: now,
        right: VrTrackedHandSample(
          headRelativeMeters: vm.Vector3(0, -.04, -.57),
          velocityMetersPerSec: vm.Vector3(1, 0, 0),
          confidence: .95,
          raised: true,
          captureTimestampMicros: capture,
          indexExtended: indexExtended,
          requireIndexEvidence: true,
          pinchStrength: pinch,
          activePinchFinger: VrPinchFinger.indexFinger,
        ),
      ),
      timestampMicros: now,
    );
  }

  void controller({bool reflected = false, String finger = 'indexFinger'}) {
    engine.updateJoystickLandmarkedHands(
      timestampMicros: t,
      rightUv: reflected ? vm.Vector2(.05, .95) : vm.Vector2(.65, .5),
      rightConfidence: .90,
      rightDepthMeters: reflected ? 1.25 : .56,
      rightPinchStrength: .99,
      rightPinchFinger: finger,
    );
  }

  VrTrackedHandSample? at(int now) =>
      engine.sampleFusedHands(nowMicros: now)?.right;

  test('a coarse wrist cannot corroborate a Faro pinch for shortcuts', () {
    faro(t, t);
    expect(at(t)!.isPrimaryPinching, isTrue);
    expect(at(t)!.canHoldPinch, isFalse);
    visor(t);
    expect(at(t)!.canHoldPinch, isFalse);
    faro(t + 10000, t, indexExtended: false);
    expect(at(t + 10000)!.canHoldPinch, isFalse,
        reason: 'a projected wrist cannot introduce a new index observation');
    faro(t + 30000, t + 30000, indexExtended: false);
    expect(at(t + 30000)!.canHoldPinch, isTrue);
    faro(t + 60000, t + 60000, indexExtended: true);
    expect(at(t + 60000)!.isIndexAiming, isTrue);
    expect(at(t + 60000)!.canHoldPinch, isFalse);
    faro(t + 90000, t + 90000);
    expect(at(t + 90000)!.indexExtended, isNull);
    expect(at(t + 90000)!.canHoldPinch, isFalse);
  });

  test('an idle or lost Faro cannot block controller shortcuts', () {
    controller(finger: 'middle');
    expect(at(t)!.canHoldPinch, isTrue);
    faro(t, t, pinch: 0);
    expect(at(t)!.canHoldPinch, isTrue);
    faro(t + 30000, t + 30000, pinch: 1);
    expect(at(t + 30000)!.isPrimaryPinching, isTrue);
    expect(at(t + 30000)!.canHoldPinch, isFalse);
    engine.updateDesktopBeaconHands(null, timestampMicros: t + 60000);
    expect(at(t + 60000)!.canHoldPinch, isTrue);
    expect(at(t + 60000)!.holdCaptureTimestampMicros, t);
  });

  test('extra readers cannot train alignment or advance finger evidence', () {
    visor(t);
    controller();
    final first = at(t)!;
    final error = engine.latestComparison!.agreementMeters!;
    expect(error, greaterThan(0));
    for (var i = 1; i <= 120; i++) {
      final next = at(t + i * 1000)!;
      expect(identical(first, next), isTrue);
      expect(next.holdCaptureTimestampMicros, t);
      expect(engine.latestComparison!.agreementMeters, error);
    }
    engine.reset();
    expect(at(t), isNull);
  });

  for (final age in [-10000, 250000, 900000, t + 1]) {
    test('Faro age $age us cannot borrow a fresh visor timestamp', () {
      visor(t);
      faro(t, t - age);
      expect(at(t)!.isIndexPinching, isFalse);
      expect(at(t + 40000)!.isIndexPinching, isFalse);
    });
  }

  test('position extrapolation never creates or extends a pinch', () {
    faro(t, t, pinch: 0);
    final hand = at(t)!;
    final moved = engine
        .sampleFusedHands(nowMicros: t + 20000, projectionSeconds: .02)!
        .right!;
    expect(
      moved.headRelativeMeters.x,
      closeTo(hand.headRelativeMeters.x + .02, .00001),
    );
    expect(moved.captureTimestampMicros, t);
    faro(t + 30000, t);
    expect(at(t + 30000)!.isIndexPinching, isFalse);
    faro(t + 40000, t + 40000);
    expect(at(t + 40000)!.isIndexPinching, isTrue);
    expect(at(t + 289999)!.isIndexPinching, isTrue);
    expect(at(t + 290000)!.isIndexPinching, isFalse);
    expect(at(t + 290000)!.holdCaptureTimestampMicros, -1);
    expect(at(t + 790001), isNull);
  });

  for (final third in [false, true]) {
    test('a reflected controller cannot select with third camera=$third', () {
      visor(t);
      if (third) faro(t, t, pinch: 0);
      controller(reflected: true);
      final hand = at(t)!;
      expect(hand.isIndexPinching, isFalse);
      expect(hand.multiViewMudraObservations, isEmpty);
      expect(hand.headRelativeMeters.x.abs(), lessThan(.10));
    });
  }

  test(
    'loss of the only pressing camera cancels before a fresh open sample',
    () {
      visor(t);
      faro(t, t);
      expect(at(t)!.isIndexPinching, isTrue);
      engine.updateDesktopBeaconHands(null, timestampMicros: t + 40000);
      visor(t + 40000);
      expect(at(t + 40000)!.holdCaptureTimestampMicros, -1);
      expect(at(t + 41000)!.holdCaptureTimestampMicros, -1);
      visor(t + 80000);
      expect(at(t + 80000)!.holdCaptureTimestampMicros, t + 80000);
    },
  );

  test(
    'thermal backoff removes visor evidence but preserves the controller',
    () {
      visor(t);
      controller();
      expect(at(t), isNotNull);
      engine.clearVisorHands();
      final sample = engine.sampleFusedHands(nowMicros: t + 10000)!;
      expect(sample.right!.isIndexPinching, isTrue);
      expect(sample.sourceLabel, 'Cámara Joystick 21 pts');
    },
  );

  for (final finger in VrPinchFinger.values) {
    test('loss of controller cancels a held ${finger.name} contact', () {
      visor(t);
      controller(finger: finger.wireName);
      expect(at(t)!.pinchStrengthFor(finger), closeTo(.99, .001));
      engine.updateJoystickLandmarkedHands(timestampMicros: t + 40000);
      visor(t + 40000);
      expect(at(t + 40000)!.holdCaptureTimestampMicros, -1);
      visor(t + 80000);
      expect(at(t + 80000)!.holdCaptureTimestampMicros, t + 80000);
    });
  }
}

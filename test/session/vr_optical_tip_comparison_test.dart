import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, VrHandLandmarks21;
import 'package:vrlizate_scene/vrlizate_scene.dart' show VrTrackedHandSample;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

const _start = 1000000;

VrHandLandmarks21 _local(
  ControllerHand side, {
  double? depth,
  bool metric = false,
  bool offscreen = false,
}) {
  final points = List.generate(
    21,
    (i) => vm.Vector3(.50 + (i % 4) * .015, .55 - (i % 4) * .02, 0),
  );
  points[0] = vm.Vector3(.5, .6, 0);
  points[9] = vm.Vector3(.5, .47, 0);
  points[4] = vm.Vector3(.4, .40, 0);
  points[8] = vm.Vector3(.49, offscreen ? -.15 : .28, 0);
  return VrHandLandmarks21(
    hand: side,
    landmarks: points,
    worldLandmarks: metric
        ? [for (final p in points) (p - points.first) * .5]
        : null,
    timestampMicros: _start,
    measuredPinchDepthMeters: depth,
    confidence: .95,
  );
}

void main() {
  late VrDualDeviceHandFusionEngine engine;
  setUp(() => engine = VrDualDeviceHandFusionEngine());

  void visor({bool left = false, bool right = false}) {
    engine.updateVisorObservation(
      timestampMicros: _start,
      leftConfidence: .96,
      rightConfidence: .96,
      measuredDepthMeters: .56,
      leftUv: left ? vm.Vector2(.4, .5) : null,
      rightUv: right ? vm.Vector2(.6, .5) : null,
    );
  }

  void controller({int time = _start, bool left = false, bool right = false}) {
    engine.updateJoystickLandmarkedHands(
      timestampMicros: time,
      leftUv: left ? vm.Vector2(.4, .5) : null,
      leftConfidence: .95,
      leftDepthMeters: .56,
      rightUv: right ? vm.Vector2(.6, .5) : null,
      rightConfidence: .95,
      rightDepthMeters: .56,
      rightPinchFinger: 'index',
      rightPinchStrength: .94,
    );
  }

  VrDualDeviceHandComparison inspect([int now = _start]) {
    engine.sampleFusedHands(nowMicros: now);
    return engine.latestComparison!;
  }

  test(
    'explicit optical positions still work, moved tips become predictions',
    () {
      final pos = vm.Vector3(0, 0, -.6);
      final local = VrTrackedHandSample(
        headRelativeMeters: pos,
        pinchTipHeadRelativeMeters: pos,
        confidence: .9,
        velocityMetersPerSec: vm.Vector3(.2, 0, 0),
      );
      expect(local.hasMeasuredTip, isTrue);
      expect(local.projectMotion(.02, moveTip: false).hasMeasuredTip, isTrue);
      expect(local.projectMotion(.02, moveTip: true).hasMeasuredTip, isFalse);
      expect(
        VrTrackedHandSample(
          headRelativeMeters: pos,
          confidence: 1,
        ).hasMeasuredTip,
        isFalse,
      );
      expect(
        VrTrackedHandSample(
          headRelativeMeters: pos,
          confidence: 1,
          pinchTipHeadRelativeMeters: vm.Vector3(double.nan, 0, -.5),
        ).hasMeasuredTip,
        isFalse,
      );
    },
  );

  test('only observed visor tips can touch, independently per hand', () {
    engine.updateVisorLandmarkedHands(
      timestampMicros: _start,
      hands: [
        _local(ControllerHand.left, depth: .50),
        _local(ControllerHand.right, metric: true),
      ],
    );
    final initial = engine.sampleFusedHands(nowMicros: _start)!;
    expect(initial.left!.hasMeasuredTip, isTrue);
    expect(initial.right!.hasMeasuredTip, isTrue);
    engine.updateVisorLandmarkedHands(
      timestampMicros: _start + 40000,
      hands: [_local(ControllerHand.right, metric: true)],
    );
    final partial = engine.sampleFusedHands(nowMicros: _start + 40000)!;
    expect(partial.left!.hasMeasuredTip, isFalse);
    expect(partial.right!.hasMeasuredTip, isTrue);
    final expired = engine.sampleFusedHands(nowMicros: _start + 290000)!;
    expect(expired.right!.hasMeasuredTip, isFalse);
  });

  test('mere normalized palm scale or an out-of-frame index cannot press', () {
    engine.updateVisorLandmarkedHands(
      timestampMicros: _start,
      hands: [
        _local(ControllerHand.left),
        _local(ControllerHand.right, metric: true, offscreen: true),
      ],
    );
    final sample = engine.sampleFusedHands(nowMicros: _start)!;
    expect(sample.left!.hasMeasuredTip, isFalse);
    expect(sample.right!.hasMeasuredTip, isFalse);
  });

  test(
    'handoff to controller keeps pinch but never turns the wrist into a fingertip',
    () {
      engine.updateVisorLandmarkedHands(
        timestampMicros: _start,
        hands: [_local(ControllerHand.right, metric: true)],
      );
      expect(
        engine.sampleFusedHands(nowMicros: _start)!.right!.hasMeasuredTip,
        isTrue,
      );
      controller(time: _start + 40000, right: true);
      engine.updateVisorLandmarkedHands(
        timestampMicros: _start + 40000,
        hands: [],
      );
      final right = engine.sampleFusedHands(nowMicros: _start + 40000)!.right!;
      expect(right.hasMeasuredTip, isFalse);
      expect(right.isIndexPinching, isTrue);
      expect(right.pinchTipHeadRelativeMeters, right.headRelativeMeters);
    },
  );

  test(
    'opposite hands never produce a perfect agreement or a false visor position',
    () {
      visor(right: true);
      controller(left: true);
      final result = inspect();
      expect(result.agreements, isEmpty);
      expect(result.visorLeftMeters, isNull);
      expect(result.fusedLeftMeters, isNotNull);
      expect(result.agreementMeters, isNull);
      expect(result.agreementPercent, isNull);
      expect(result.summaryBadge, contains('Sin comparación'));
      expect(result.summaryBadge, isNot(contains('100%')));
    },
  );

  test('left-only pair uses the actual synchronized measurements', () {
    visor(left: true);
    controller(left: true);
    final result = inspect();
    final pair = result.agreements.single;
    expect(pair.hand, ControllerHand.left);
    expect(pair.pair, VrHandCameraPair.visorJoystick);
    expect(
      pair.meters,
      result.visorLeftMeters!.distanceTo(result.joystickLeftMeters!),
    );
    expect(result.agreementMeters, pair.meters);
    expect(result.agreementPercent, pair.percent);
    expect(inspect(_start + 250000).agreements, isEmpty);
  });

  test('the inspector excludes observations too far apart for calibration', () {
    visor(right: true);
    controller(right: true, time: _start + 120001);
    expect(inspect(_start + 120001).agreements, isEmpty);
  });

  test('both hands, all three camera pairs and worst-case summary', () {
    visor(left: true, right: true);
    controller(left: true, right: true);
    final faro =
        VrTriNodeDepthSolution(
          timestampMicros: _start,
          sequence: 1,
          computerToVisorMeters: 1,
          computerToJoystickMeters: .8,
          visorToJoystickMeters: .5,
          visorRoomPosition: vm.Vector3.zero(),
          joystickRoomPosition: vm.Vector3.zero(),
          deskClearanceMeters: 1,
          visorAzimuthRadians: 0,
          yawAnchorCorrectionRadians: 0,
          leftHandRelHead: vm.Vector3(-.1, -.22, -.82),
          rightHandRelHead: vm.Vector3(.1, -.1, -.56),
          leftHandConfidence: .95,
          rightHandConfidence: .95,
          leftHandRaised: true,
          rightHandRaised: true,
          leftPinchStrength: 0,
          rightPinchStrength: 0,
          gesture: VrBeaconHandGesture.none,
          confidence: .95,
          activeModalitiesMask: VrTriNodeDepthSolution.freshHandCapture,
        ).toTrackedHandsSnapshot(
          leftCaptureTimestampMicros: _start,
          rightCaptureTimestampMicros: _start,
        );
    expect(faro.left!.hasMeasuredTip, isFalse);
    expect(faro.right!.hasMeasuredTip, isFalse);
    engine.updateDesktopBeaconHands(faro, timestampMicros: _start);
    final result = inspect();
    expect(result.agreements, hasLength(6));
    for (final side in [ControllerHand.left, ControllerHand.right]) {
      expect(
        result.agreements
            .where((pair) => pair.hand == side)
            .map((pair) => pair.pair),
        unorderedEquals(VrHandCameraPair.values),
      );
    }
    expect(
      result.agreementMeters,
      closeTo(result.visorLeftMeters!.distanceTo(result.pcLeftMeters!), 1e-6),
    );
    for (final pair in result.agreements) {
      expect(result.agreementPercent!, lessThanOrEqualTo(pair.percent));
    }
  });
}

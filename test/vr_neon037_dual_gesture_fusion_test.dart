import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show VrHandPosture;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void main() {
  group('NEON-037 · VrDualDeviceHandFusionEngine Joystick+Visor gesture fusion', () {
    test('fuses Joystick 21-pt hand gestures/openness into VrTrackedHandsSnapshot & summaryBadge', () {
      final engine = VrDualDeviceHandFusionEngine();

      // Joystick 2D phone streams both hands + ademanes (open_palm & thumbs_up).
      engine.updateJoystickLandmarkedHands(
        timestampMicros: 100000,
        cameraRole: 'front_upper',
        leftUv: vm.Vector2(0.32, 0.56),
        leftConfidence: 0.92,
        leftDepthMeters: 0.44,
        leftGesture: 'open_palm',
        leftOpenness: 0.92,
        rightUv: vm.Vector2(0.68, 0.54),
        rightConfidence: 0.94,
        rightDepthMeters: 0.42,
        rightGesture: 'thumbs_up',
        rightOpenness: 0.35,
      );

      final snap = engine.sampleFusedHands(nowMicros: 120000);
      expect(snap, isNotNull);
      expect(snap!.left?.posture, VrHandPosture.openPalm);
      expect(snap.left?.openness, closeTo(0.92, 0.01));
      expect(snap.right?.posture, VrHandPosture.thumbsUp);
      expect(snap.right?.openness, closeTo(0.35, 0.01));

      final comp = engine.latestComparison;
      expect(comp, isNotNull);
      expect(comp!.joystickSeesLeft, isTrue);
      expect(comp.joystickSeesHand, isTrue);
      expect(comp.fusedLeftPosture, VrHandPosture.openPalm);
      expect(comp.fusedRightPosture, VrHandPosture.thumbsUp);
      expect(comp.summaryBadge, contains('Joystick'));
      expect(comp.summaryBadge, contains('✋'));
      expect(comp.summaryBadge, contains('👍'));
    });
  });
}

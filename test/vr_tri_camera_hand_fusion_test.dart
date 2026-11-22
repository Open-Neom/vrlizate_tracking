import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart'
    show ControllerHand, VrHandLandmarks21, VrPinchFinger;
import 'package:vrlizate_scene/vrlizate_scene.dart'
    show VrTrackedHandSample, VrTrackedHandsSnapshot;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

List<vm.Vector3> _visorLandmarks({
  required double cx,
  required double cy,
  double palmSpan = 0.16,
  int? pinchTipIdx,
}) {
  final pts = List<vm.Vector3>.generate(
    21,
    (i) => vm.Vector3(cx + (i % 4) * 0.01, cy, 0),
  );
  pts[0] = vm.Vector3(cx, cy + palmSpan * 0.5, 0);
  pts[9] = vm.Vector3(cx, cy - palmSpan * 0.5, 0);
  pts[4] = vm.Vector3(cx - palmSpan * 0.12, cy - palmSpan * 0.3, 0);
  pts[8] = vm.Vector3(cx + palmSpan * 0.5, cy - palmSpan * 0.85, 0);
  pts[12] = vm.Vector3(cx + palmSpan * 0.6, cy - palmSpan * 0.90, 0);
  pts[16] = vm.Vector3(cx + palmSpan * 0.7, cy - palmSpan * 0.80, 0);
  pts[20] = vm.Vector3(cx + palmSpan * 0.8, cy - palmSpan * 0.70, 0);
  if (pinchTipIdx != null) {
    pts[pinchTipIdx] = pts[4] + vm.Vector3(0.004, 0.002, 0);
  }
  return pts;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Tri-Camera Hand & 4-Finger Pinch Fusion (Visor + Joystick + PC Faro)', () {
    test(
      'fuses all 3 cameras simultaneously, rejects an occluded outlier camera, and votes anti-occlusion 4-finger Pinch',
      () {
        final fusion = VrDualDeviceHandFusionEngine(
          initialVisorProfile: VrCameraFovProfile.unverifiedStandard,
        );
        const ts = 2000000;

        // 1. Visor (C1) sees right hand at center-right, thumb occluded (no pinch).
        fusion.updateVisorLandmarkedHands(
          timestampMicros: ts,
          hands: [
            VrHandLandmarks21(
              hand: ControllerHand.right,
              landmarks: _visorLandmarks(cx: 0.62, cy: 0.48, palmSpan: 0.14),
              confidence: 0.92,
              timestampMicros: ts,
            ),
          ],
        );

        // 2. Desktop Faro (C_PC) sees right hand at agreeing 3D position AND
        //    clearly sees Middle-finger Pinch (Menu toggle) from frontal angle!
        fusion.updateDesktopBeaconHands(
          VrTrackedHandsSnapshot(
            timestampMicros: ts,
            right: VrTrackedHandSample(
              headRelativeMeters: vm.Vector3(0.09, -0.05, -0.45),
              confidence: 0.90,
              raised: true,
              pinchStrength: 0.91,
              activePinchFinger: VrPinchFinger.middleFinger,
              fingerPinchStrengths: const {VrPinchFinger.middleFinger: 0.91},
            ),
          ),
          timestampMicros: ts,
        );

        // 3. Joystick (C3) sees right hand with a wild ghost/occluded reflection
        //    far off to the left -> 3-camera outlier rejection should drop it
        //    from position while still reporting tri_camera_3d mode.
        fusion.updateJoystickLandmarkedHands(
          timestampMicros: ts,
          rightUv: vm.Vector2(0.05, 0.95),
          rightConfidence: 0.55,
          rightDepthMeters: 1.25,
          rightPinchStrength: 0.0,
          leftUv: vm.Vector2(0.28, 0.55),
          leftConfidence: 0.88,
          leftDepthMeters: 0.52,
          leftPinchStrength: 0.88,
          leftPinchFinger: 'ringFinger',
        );

        final snap = fusion.sampleFusedHands(nowMicros: ts);
        expect(snap, isNotNull);
        expect(fusion.latestComparison?.activeFusionMode, 'tri_camera_3d');
        expect(fusion.latestComparison?.activeCameraCount, 3);
        expect(fusion.latestComparison?.pcSeesRight, isTrue);
        expect(fusion.latestComparison?.joystickSeesLeft, isTrue);

        // Right hand: kept near Visor+PC agreeing x > 0 (outlier Joystick x=-0.25 rejected!)
        expect(snap!.right, isNotNull);
        expect(snap.right!.headRelativeMeters.x, greaterThan(0.02));
        // Anti-occlusion Pinch voting: PC saw middle pinch even though Visor thumb was occluded!
        expect(snap.right!.activePinchFinger, VrPinchFinger.middleFinger);
        expect(
          snap.right!.pinchStrengthFor(VrPinchFinger.middleFinger),
          greaterThan(0.85),
        );

        // Left hand: seen ONLY by upward Joystick (resting below Visor FOV!) with ring pinch!
        expect(snap.left, isNotNull);
        expect(snap.left!.activePinchFinger, VrPinchFinger.ringFinger);
        expect(
          snap.left!.pinchStrengthFor(VrPinchFinger.ringFinger),
          greaterThan(0.80),
        );
      },
    );

    test(
      'seamless 360-degree handoff: when PC loses hands or Visor loses low hands, remaining cameras keep tracking at 0ms cut',
      () {
        final fusion = VrDualDeviceHandFusionEngine(
          initialVisorProfile: VrCameraFovProfile.unverifiedStandard,
        );

        // Phase A: Both Visor and Joystick see right hand -> learns ergonomic alignment.
        for (var i = 0; i < 4; i++) {
          final ts = 1000000 + i * 33000;
          fusion.updateVisorLandmarkedHands(
            timestampMicros: ts,
            hands: [
              VrHandLandmarks21(
                hand: ControllerHand.right,
                landmarks: _visorLandmarks(cx: 0.60, cy: 0.48, palmSpan: 0.16),
                confidence: 0.94,
                timestampMicros: ts,
              ),
            ],
          );
          fusion.updateJoystickLandmarkedHands(
            timestampMicros: ts,
            rightUv: vm.Vector2(0.55, 0.52),
            rightConfidence: 0.88,
            rightDepthMeters: 0.50,
            rightPinchStrength: 0.0,
          );
          fusion.sampleFusedHands(nowMicros: ts);
        }
        final alignedPos = fusion.latestComparison!.fusedRightMeters!;

        // Phase B: User lowers hand below Visor FOV -> Visor sees nothing,
        // Joystick keeps seeing hand with Index Pinch -> smooth handoff near alignedPos!
        const tsB = 1200000;
        fusion.updateVisorLandmarkedHands(timestampMicros: tsB, hands: const []);
        fusion.updateJoystickLandmarkedHands(
          timestampMicros: tsB,
          rightUv: vm.Vector2(0.55, 0.54),
          rightConfidence: 0.90,
          rightDepthMeters: 0.50,
          rightPinchStrength: 0.92,
          rightPinchFinger: 'indexFinger',
        );
        final handoff = fusion.sampleFusedHands(nowMicros: tsB);
        expect(handoff?.right, isNotNull);
        expect(fusion.latestComparison?.activeFusionMode, 'joystick_only');
        expect(handoff!.right!.isIndexPinching, isTrue);
        expect(
          (handoff.right!.headRelativeMeters - alignedPos).length,
          lessThan(0.18),
        );
      },
    );

    test(
      'VRB1 140-byte wire protocol round-trips 4-finger active pinch fingers for both hands with zero packet expansion',
      () {
        final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
        final sol = VrTriNodeDepthSolution(
          timestampMicros: 5550000,
          sequence: 42,
          computerToVisorMeters: 1.45,
          computerToJoystickMeters: 1.12,
          visorToJoystickMeters: 0.44,
          visorRoomPosition: vm.Vector3(0.02, 1.62, -0.05),
          joystickRoomPosition: vm.Vector3(0.15, 1.18, -0.35),
          deskClearanceMeters: 0.98,
          visorAzimuthRadians: 0.12,
          yawAnchorCorrectionRadians: 0.01,
          leftHandRelHead: vm.Vector3(-0.22, -0.10, -0.52),
          rightHandRelHead: vm.Vector3(0.20, -0.08, -0.50),
          leftHandConfidence: 0.92,
          rightHandConfidence: 0.95,
          leftHandRaised: true,
          rightHandRaised: true,
          leftPinchStrength: 0.89,
          rightPinchStrength: 0.93,
          leftActivePinchFinger: VrPinchFinger.middleFinger,
          rightActivePinchFinger: VrPinchFinger.pinkyFinger,
          gesture: VrBeaconHandGesture.rightPinch,
          confidence: 0.94,
        );

        final encoded = VrDesktopBeaconWire.encodeBeaconState(
          sessionKey: key,
          solution: sol,
        );
        expect(encoded.length, VrDesktopBeaconWire.beaconStatePacketBytes);

        final decoded = VrDesktopBeaconWire.decodeBeaconState(
          sessionKey: key,
          datagram: encoded,
        );
        expect(decoded, isNotNull);
        expect(decoded!.leftActivePinchFinger, VrPinchFinger.middleFinger);
        expect(decoded.rightActivePinchFinger, VrPinchFinger.pinkyFinger);

        final snap = decoded.toTrackedHandsSnapshot();
        expect(snap.left?.activePinchFinger, VrPinchFinger.middleFinger);
        expect(snap.right?.activePinchFinger, VrPinchFinger.pinkyFinger);
      },
    );
  });
}

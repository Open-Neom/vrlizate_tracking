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

  test('render ticks and visor infill preserve each wrist capture', () {
    final fusion = VrDualDeviceHandFusionEngine();
    VrHandLandmarks21 hand(ControllerHand side, int stamp) => VrHandLandmarks21(
      hand: side,
      landmarks: _visorLandmarks(
        cx: side == ControllerHand.left ? 0.35 : 0.65,
        cy: 0.50,
      ),
      confidence: 0.95,
      timestampMicros: stamp,
    );
    const start = 1000000;
    fusion.updateVisorLandmarkedHands(
      timestampMicros: start,
      hands: [
        hand(ControllerHand.left, start),
        hand(ControllerHand.right, start),
      ],
    );
    fusion.updateVisorLandmarkedHands(
      timestampMicros: start + 40000,
      hands: [hand(ControllerHand.right, start + 40000)],
    );
    for (final t in [start + 40000, start + 60000]) {
      final hands = fusion.sampleFusedHands(nowMicros: t)!;
      expect(hands.left!.captureTimestampMicros, start);
      expect(hands.right!.captureTimestampMicros, start + 40000);
    }
  });

  test('a repeated visor inference keeps its first local receipt time', () {
    var now = 1000000;
    final service = VrSpatialTrackingService(
      observeLifecycle: false,
      monotonicMicroseconds: () => now,
    );
    addTearDown(service.dispose);
    final sample = VrHandLandmarks21(
      hand: ControllerHand.right,
      confidence: 0.95,
      landmarks: _visorLandmarks(cx: 0.6, cy: 0.5),
      timestampMicros: 77,
    );
    service.visualTracking.onHandsDetected!.call([sample], 77);
    expect(
      service.sampleTrackedHands()!.right!.captureTimestampMicros,
      1000000,
    );
    now += 300000;
    service.visualTracking.onHandsDetected!.call([sample], 77);
    expect(
      service.sampleTrackedHands()!.right!.captureTimestampMicros,
      1000000,
    );
    now += 600000;
    expect(service.sampleTrackedHands(), isNull);
  });

  test('a coarse controller frame retires its previous optical gesture', () {
    final fusion = VrDualDeviceHandFusionEngine();
    final uv = vm.Vector2(0.6, 0.5);
    fusion.updateJoystickLandmarkedHands(
      timestampMicros: 100000,
      rightUv: uv,
      rightConfidence: 0.95,
      rightGesture: 'fist',
      rightPinchStrength: 0.95,
    );
    expect(
      fusion
          .sampleFusedHands(nowMicros: 100000)!
          .right!
          .multiViewMudraObservations,
      isNotEmpty,
    );
    fusion.updateJoystickObservation(
      timestampMicros: 145000,
      handUv: uv,
      confidence: 0.75,
    );
    final right = fusion.sampleFusedHands(nowMicros: 150000)!.right!;
    expect(right.multiViewMudraObservations, isEmpty);
    expect(right.isPinching, isFalse);
    expect(right.captureTimestampMicros, 145000);
  });

  test(
    'one camera cannot advance another camera’s held gesture on the same wrist',
    () {
      final fusion = VrDualDeviceHandFusionEngine();
      fusion.updateJoystickLandmarkedHands(
        timestampMicros: 100000,
        rightUv: vm.Vector2(0.6, 0.5),
        rightConfidence: 0.95,
      );
      for (final t in [150000, 200000, 300000, 450000]) {
        fusion.updateVisorObservation(
          timestampMicros: t,
          rightUv: vm.Vector2(0.6, 0.5),
          rightConfidence: 0.95,
        );
        final right = fusion.sampleFusedHands(nowMicros: t)!.right!;
        expect(right.captureTimestampMicros, t);
        expect(right.holdCaptureTimestampMicros, 100000);
      }
    },
  );

  test('a legacy Faro position does not veto measured controller fingers', () {
    final fusion = VrDualDeviceHandFusionEngine();
    fusion.updateDesktopBeaconHands(
      VrTrackedHandsSnapshot(
        right: VrTrackedHandSample(
          headRelativeMeters: vm.Vector3(0.12, -0.08, -0.6),
          captureTimestampMicros: -1,
          confidence: 0.9,
        ),
        timestampMicros: 100000,
      ),
      timestampMicros: 100000,
    );
    expect(
      fusion
          .sampleFusedHands(nowMicros: 100000)!
          .right!
          .holdCaptureTimestampMicros,
      -1,
    );
    fusion.updateJoystickLandmarkedHands(
      timestampMicros: 150000,
      rightUv: vm.Vector2(0.6, 0.5),
      rightConfidence: 0.95,
    );
    final right = fusion.sampleFusedHands(nowMicros: 150000)!.right!;
    expect(fusion.latestComparison!.pcSeesRight, isTrue);
    expect(right.holdCaptureTimestampMicros, 150000);
    expect(right.multiViewMudraObservations, hasLength(1));
  });

  test('Faro VRB1 certifies new physical wrist captures only', () {
    final solver = VrTriNodeDepthSolver();
    const webcam = VrTriNodeDepthSolution.modalityWebcamAi;
    VrDesktopVisionFrame camera(int stamp) => VrDesktopVisionFrame(
      timestampMicros: stamp,
      nose: const VrDesktopKeypoint2D(0.5, 0.3),
      leftShoulder: const VrDesktopKeypoint2D(0.62, 0.45),
      rightShoulder: const VrDesktopKeypoint2D(0.38, 0.45),
      rightWrist: const VrDesktopKeypoint2D(0.40, 0.52),
    );
    final observed = solver.solve(
      nowMicros: 100000,
      vision: camera(100000),
      activeModalitiesMask: webcam,
    );
    expect(observed.hasFreshHandCapture, isTrue);
    final packet = VrDesktopBeaconWire.encodeBeaconState(
      sessionKey: const [1, 2, 3],
      solution: observed,
    );
    expect(packet.length, VrDesktopBeaconWire.beaconStatePacketBytes);
    final decoded = VrDesktopBeaconWire.decodeBeaconState(
      sessionKey: const [1, 2, 3],
      datagram: packet,
    )!;
    expect(decoded.hasFreshHandCapture, isTrue);
    final predictor = VrBeaconDeadReckoningGate()
      ..ingestReceived(decoded, receivedAtMicros: 200000);
    final predicted = predictor.predictAt(225000)!;
    expect(
      predicted.toTrackedHandsSnapshot().right!.captureTimestampMicros,
      -1,
    );
    expect(
      predicted
          .toTrackedHandsSnapshot(rightCaptureTimestampMicros: 200000)
          .right!
          .captureTimestampMicros,
      200000,
    );
    final repeated = solver.solve(
      nowMicros: 140000,
      vision: camera(100000),
      activeModalitiesMask: webcam,
    );
    expect(repeated.hasFreshHandCapture, isFalse);
    final synthetic = solver.solve(
      nowMicros: 170000,
      vision: camera(170000),
      activeModalitiesMask:
          webcam | VrTriNodeDepthSolution.modalitySyntheticAssist,
    );
    expect(synthetic.hasFreshHandCapture, isFalse);
    final next = solver.solve(
      nowMicros: 200000,
      vision: camera(200000),
      activeModalitiesMask: webcam,
    );
    expect(next.hasFreshHandCapture, isTrue);
  });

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

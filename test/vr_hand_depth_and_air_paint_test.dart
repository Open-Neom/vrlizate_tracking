import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, VrHandLandmarks21;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

List<vm.Vector3> _handLandmarks({
  required double cx,
  required double cy,
  required double palmSpan,
  bool indexPinch = false,
}) {
  final pts = List<vm.Vector3>.generate(
    21,
    (i) => vm.Vector3(cx + (i % 4) * 0.01, cy, 0),
  );
  pts[0] = vm.Vector3(cx, cy + palmSpan * 0.5, 0); // wrist
  pts[9] = vm.Vector3(cx, cy - palmSpan * 0.5, 0); // middle MCP
  pts[4] = vm.Vector3(cx - palmSpan * 0.15, cy - palmSpan * 0.35, 0);
  pts[8] = indexPinch
      ? pts[4] + vm.Vector3(0.004, 0.002, 0)
      : vm.Vector3(cx + palmSpan * 0.55, cy - palmSpan * 0.9, 0);
  pts[12] = vm.Vector3(cx + palmSpan * 0.65, cy - palmSpan * 0.95, 0);
  pts[16] = vm.Vector3(cx + palmSpan * 0.72, cy - palmSpan * 0.85, 0);
  pts[20] = vm.Vector3(cx + palmSpan * 0.78, cy - palmSpan * 0.72, 0);
  return pts;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'palm-span metric depth responds to closer vs farther hands and computes exact pinch tip',
    () {
      final fusion = VrDualDeviceHandFusionEngine(
        initialVisorProfile: VrCameraFovProfile.unverifiedStandard,
      );

      // Farther hand (smaller palm span 0.10 in image)
      fusion.updateVisorLandmarkedHands(
        timestampMicros: 1000000,
        hands: [
          VrHandLandmarks21(
            hand: ControllerHand.right,
            landmarks: _handLandmarks(
              cx: 0.55,
              cy: 0.45,
              palmSpan: 0.10,
              indexPinch: true,
            ),
            confidence: 0.95,
            timestampMicros: 1000000,
          ),
        ],
      );
      final farSnap = fusion.sampleFusedHands(nowMicros: 1000000);
      expect(farSnap?.right, isNotNull);
      final farDepth = farSnap!.right!.palmDepthMeters;

      // Closer hand (larger palm span 0.24 in image) -> significantly smaller depth Z
      for (var step = 1; step <= 6; step++) {
        final ts = 1000000 + step * 33000;
        fusion.updateVisorLandmarkedHands(
          timestampMicros: ts,
          hands: [
            VrHandLandmarks21(
              hand: ControllerHand.right,
              landmarks: _handLandmarks(
                cx: 0.55,
                cy: 0.45,
                palmSpan: 0.24,
                indexPinch: true,
              ),
              confidence: 0.95,
              timestampMicros: ts,
            ),
          ],
        );
      }
      final nearSnap = fusion.sampleFusedHands(nowMicros: 1000000 + 6 * 33000);
      expect(nearSnap?.right, isNotNull);
      final nearDepth = nearSnap!.right!.palmDepthMeters;

      expect(nearDepth, lessThan(farDepth - 0.12));
      expect(nearSnap.right!.isIndexPinching, isTrue);
      expect(nearSnap.right!.pinchTipHeadRelativeMeters.z, lessThan(0));
    },
  );

  test(
    'Air Paint records live strokes from pinch tip and bumps airPaintRevision on every point',
    () {
      var nowUs = 1000000;
      final service = VrSpatialTrackingService(
        observeLifecycle: false,
        monotonicMicroseconds: () => nowUs,
      );
      addTearDown(service.dispose);

      expect(service.airPaintRevision, 0);
      service.setAirPaintEnabled(true);
      expect(service.handLandmarkerEnabled, isTrue);
      final revAfterEnable = service.airPaintRevision;
      expect(revAfterEnable, greaterThan(0));

      // Move right hand across the camera while holding Index Pinch.
      for (var i = 0; i < 4; i++) {
        nowUs += 33000;
        service.visualTracking.onHandsDetected?.call([
          VrHandLandmarks21(
            hand: ControllerHand.right,
            landmarks: _handLandmarks(
              cx: 0.35 + i * 0.10,
              cy: 0.45 - i * 0.04,
              palmSpan: 0.18,
              indexPinch: true,
            ),
            confidence: 0.94,
            timestampMicros: nowUs,
          ),
        ], nowUs);
      }

      expect(service.airPaintStrokes, hasLength(1));
      expect(service.airPaintStrokes.first.points.length, greaterThanOrEqualTo(3));
      expect(service.airPaintRevision, greaterThan(revAfterEnable));

      final snap = service.sampleTrackedHands();
      expect(snap?.airPaintActive, isTrue);

      service.clearAirPaintStrokes();
      expect(service.airPaintStrokes, isEmpty);
    },
  );

  test(
    'dedicated hand-detection mode switches visualTracking analysisMaxHz to ~15-30 Hz',
    () {
      final session = VrVisualTrackingSession();
      addTearDown(session.dispose);

      expect(session.analysisMaxHz, closeTo(1.0, 0.01));
      session.setHandDetectionEnabled(true);
      expect(session.analysisMaxHz, greaterThanOrEqualTo(15.0));
      session.setBodyDetectionEnabled(true);
      // Heavy ML Kit body pose falls back to conservative 1 Hz budget.
      expect(session.analysisMaxHz, closeTo(1.0, 0.01));
    },
  );
}

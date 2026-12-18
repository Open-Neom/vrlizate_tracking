import 'package:flutter_test/flutter_test.dart';
import 'package:vrlizate_tracking/session/vr_spatial_tracking_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('hand capture age expires optical votes before visual continuity', () {
    var now = 2000000;
    final tracker = VrSpatialTrackingService(
      observeLifecycle: false,
      monotonicMicroseconds: () => now,
    );
    final source = Object();
    addTearDown(tracker.dispose);

    void emit(int revision, int age) {
      tracker.updateLiveControllerTelemetry(
        stickX: 0,
        stickY: 0,
        passthroughMix: 0,
        spatialHudVisible: false,
        handTrackingSource: 'mediapipe_21',
        handFrameSource: source,
        handFrameRevision: revision,
        handFrameAgeUs: age,
        newHandFrame: true,
        handU: .71,
        handV: .5,
        handConfidence: .95,
        rightHandPinchStrength: .95,
        rightHandPinchFinger: 'indexFinger',
        leftHandU: .29,
        leftHandV: .5,
        leftHandConfidence: .97,
        leftHandPinchStrength: .95,
        leftHandPinchFinger: 'indexFinger',
      );
    }

    emit(1, 350000);
    final old = tracker.sampleTrackedHands()!;
    for (final hand in [old.left!, old.right!]) {
      expect(hand.captureTimestampMicros, now - 350000);
      expect(hand.pinchStrength, 0);
    }
    now += 60000;
    emit(1, 0);
    expect(tracker.sampleTrackedHands()!.right!.pinchStrength, 0);
    emit(2, 10000);
    final fresh = tracker.sampleTrackedHands()!;
    expect(fresh.right!.captureTimestampMicros, now - 10000);
    expect(fresh.right!.pinchStrength, greaterThan(.8));
    expect(fresh.left!.pinchStrength, greaterThan(.8));
    now += 240000;
    expect(tracker.sampleTrackedHands()!.right!.pinchStrength, 0);
    emit(3, -1);
    expect(tracker.sampleTrackedHands()?.right, isNull);
    emit(4, 800000);
    expect(tracker.sampleTrackedHands()?.left, isNull);
  });

  test(
    'zoom fusion counts distinct fresh camera captures, not stick ticks',
    () {
      var now = 2000000;
      final tracker = VrSpatialTrackingService(
        observeLifecycle: false,
        monotonicMicroseconds: () => now,
      );
      final source = Object();
      addTearDown(tracker.dispose);

      void emit(int revision, int age) {
        tracker.updateLiveControllerTelemetry(
          stickX: .5,
          stickY: 0,
          passthroughMix: 0,
          spatialHudVisible: false,
          handTrackingSource: 'mediapipe_21',
          handFrameSource: source,
          handFrameRevision: revision,
          handFrameAgeUs: age,
          newHandFrame: true,
          handU: .71,
          handV: .5,
          handConfidence: .95,
        );
      }

      emit(1, 10000);
      final fresh = tracker.latestVMudraState;
      expect(fresh.contributingCameras, hasLength(1));
      now += 60000;
      emit(1, 0);
      expect(tracker.latestVMudraState, same(fresh));
      now += 180000;
      emit(1, 0);
      expect(tracker.latestVMudraState.contributingCameras, isEmpty);
      now += 60000;
      emit(2, 260000);
      expect(tracker.latestVMudraState.contributingCameras, isEmpty);
      now += 60000;
      emit(3, 10000);
      expect(tracker.latestVMudraState.contributingCameras, hasLength(1));
    },
  );
}

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, VrHandLandmarks21;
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

  test(
    'visor 21-pt visual hands stay continuous while vMudra evaluation waits for spaced settled pose changes',
    () {
      var now = 5000000;
      final tracker = VrSpatialTrackingService(
        observeLifecycle: false,
        monotonicMicroseconds: () => now,
      );
      addTearDown(tracker.dispose);

      VrHandLandmarks21 makeVisorHand({required double tipScale, required int ts}) {
        final norm = List<vm.Vector3>.generate(21, (_) => vm.Vector3(0.5, 0.5, 0));
        norm[0] = vm.Vector3(0.5, 0.7, 0);
        norm[9] = vm.Vector3(0.5, 0.55, 0);
        final world = List<vm.Vector3>.generate(21, (_) => vm.Vector3.zero());
        world[0] = vm.Vector3(0, 0, 0);
        world[9] = vm.Vector3(0, 0.09, 0);
        world[4] = vm.Vector3(-0.04, 0.09 * tipScale, 0);
        world[8] = vm.Vector3(-0.02, 0.16 * tipScale, 0);
        world[12] = vm.Vector3(0.0, 0.17 * tipScale, 0);
        world[16] = vm.Vector3(0.02, 0.16 * tipScale, 0);
        world[20] = vm.Vector3(0.04, 0.14 * tipScale, 0);
        return VrHandLandmarks21(
          hand: ControllerHand.right,
          landmarks: norm,
          worldLandmarks: world,
          confidence: 0.95,
          timestampMicros: ts,
        );
      }

      // 1. Continuously moving visor hand (12 frames @ 40 ms):
      //    visual hand stays tracked, ZERO tri-camera vMudra classifications!
      for (var i = 0; i < 12; i++) {
        now += 40000;
        final hand = makeVisorHand(tipScale: 0.4 + (i % 5) * 0.25, ts: now);
        tracker.visualTracking.onHandsDetected!(<VrHandLandmarks21>[hand], now);
        expect(tracker.sampleTrackedHands()?.right?.isTracked, isTrue);
      }
      expect(tracker.vMudraEvaluationsCount, 0);
      expect(tracker.vMudraSkippedCount, 12);

      // 2. Settle into open palm (tipScale = 1.15) for 2.0 s (50 frames @ 40 ms):
      //    classifies ONCE after settling, then skips all unchanged frames!
      for (var i = 0; i < 50; i++) {
        now += 40000;
        final hand = makeVisorHand(tipScale: 1.15, ts: now);
        tracker.visualTracking.onHandsDetected!(<VrHandLandmarks21>[hand], now);
      }
      expect(tracker.vMudraEvaluationsCount, 1);
      expect(tracker.vMudraSkippedCount, greaterThan(55));

      // 3. Change to curled fist (tipScale = 0.45) and settle for 1.2 s:
      //    detects the differentiated pose and classifies ONCE more!
      for (var i = 0; i < 30; i++) {
        now += 40000;
        final hand = makeVisorHand(tipScale: 0.45, ts: now);
        tracker.visualTracking.onHandsDetected!(<VrHandLandmarks21>[hand], now);
      }
      expect(tracker.vMudraEvaluationsCount, 2);
      expect(tracker.sampleTrackedHands()?.right?.isTracked, isTrue);
    },
  );
}

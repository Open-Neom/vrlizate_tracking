import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

class _FakeUnifiedArCorePlatform implements VrSpatialTrackingPlatform {
  final StreamController<dynamic> controller = StreamController<dynamic>.broadcast();
  bool started = false;

  @override
  Future<Map<dynamic, dynamic>> availability() async => {
    'supported': true,
    'installed': true,
    'reason': 'available',
    'sharedCameraImplemented': true,
  };

  @override
  Future<bool> cameraPermission({required bool request}) async => true;

  @override
  Stream<dynamic> get events => controller.stream;

  @override
  Future<Map<dynamic, dynamic>> start() async {
    started = true;
    return {
      'started': true,
      'reason': 'started',
      'passthroughTextureId': 77,
    };
  }

  @override
  Future<void> stop() async {
    started = false;
  }
}

void main() {
  test(
    'Unified ARCore MR parses 6DoF pose + hardware passthroughTextureId + 8x6 depth grid + zero-copy MediaPipe hands simultaneously',
    () async {
      var nowUs = 1000000;
      final platform = _FakeUnifiedArCorePlatform();
      final service = VrSpatialTrackingService(
        platform: platform,
        observeLifecycle: false,
        monotonicMicroseconds: () => nowUs,
      );
      addTearDown(() async {
        service.dispose();
        await platform.controller.close();
      });

      await service.start();
      addTearDown(service.stop);

      await service.setUnifiedArCoreMrEnabled(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(service.unifiedArCoreMrEnabled, isTrue);
      expect(service.arCorePassthroughTextureId, 77);

      // Build 21 landmarks with Index Pinch engaged.
      final lms = List<Map<String, double>>.generate(
        21,
        (i) => {'x': 0.50 + (i % 4) * 0.01, 'y': 0.48, 'z': 0.0},
      );
      lms[0] = {'x': 0.50, 'y': 0.58, 'z': 0.0};
      lms[9] = {'x': 0.50, 'y': 0.42, 'z': 0.0};
      lms[4] = {'x': 0.48, 'y': 0.44, 'z': 0.0};
      lms[8] = {'x': 0.482, 'y': 0.441, 'z': 0.0};

      nowUs += 34000;
      final frame = <String, dynamic>{
        'timestampNs': nowUs * 1000,
        'frameTimestampNs': nowUs * 1000,
        'state': 'tracking',
        'reason': 'none',
        'position': [0.12, 0.04, -0.35],
        'orientation': [0.0, 0.0, 0.0, 1.0],
        'centerDepthMeters': 1.42,
        'depthGridWidth': 4,
        'depthGridHeight': 3,
        'depthGridMm': [
          2200, 2200, 2200, 2200,
          2200, 850, 850, 2200,
          1400, 1400, 1400, 1400,
        ],
        'planes': [
          {
            'id': 'wall_1',
            'isVertical': true,
            'center': [0.0, 1.4, -2.4],
            'normal': [0.0, 0.0, 1.0],
            'extentX': 3.0,
            'extentZ': 2.5,
          },
        ],
        'handObservationAgeUs': 14000,
        'hands': [
          {
            'handedness': 'right',
            'score': 0.95,
            'landmarks': lms,
            'previewTextureUv': List.generate(42, (i) => i.isEven ? .67 : .31),
          },
        ],
      };
      platform.controller.add(frame);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(service.latestArCoreDepthMeters, closeTo(1.42, 1e-3));
      expect(service.latestDepthGrid, isNotNull);
      expect(service.latestDepthGrid!.centerDepthMeters, closeTo(0.85, 0.05));
      expect(service.roomGuardian.planes.length, 1);

      final hands = service.sampleTrackedHands();
      expect(hands, isNotNull);
      expect(hands!.right?.isTracked, isTrue);
      expect(hands.right?.isIndexPinching, isTrue);
      expect(hands.right?.captureTimestampMicros, nowUs - 14000);
      expect(service.arCoreHandProjection.right.first.dx, .67);
      expect(service.arCoreHandProjection.right.first.dy, .31);
      expect(service.arCoreHandProjection.left, isEmpty);
      final notifiedWhenExpired = Completer<void>();
      service.addListener(() {
        if (service.arCoreHandProjection.right.isEmpty &&
            !notifiedWhenExpired.isCompleted) {
          notifiedWhenExpired.complete();
        }
      });
      nowUs += 250000 - 14000;
      expect(service.arCoreHandProjection.right, isEmpty);
      await notifiedWhenExpired.future.timeout(const Duration(seconds: 2));

      Future<void> emit({bool paused = false}) async {
        nowUs += 34000;
        platform.controller.add({
          ...frame,
          'timestampNs': nowUs * 1000,
          'frameTimestampNs': nowUs * 1000,
          if (paused) 'handsStatus': 'thermal_backoff',
        });
        await Future<void>.delayed(Duration.zero);
      }

      await emit();
      expect(service.sampleTrackedHands()?.right?.isIndexPinching, isTrue);
      await emit(paused: true);
      expect(service.handInferencePausedByHeat, isTrue);
      expect(service.arCoreHandProjection.right, isEmpty);
      expect(service.sampleTrackedHands()?.right, isNull);
      expect(service.arCorePassthroughTextureId, 77);
      await emit();
      expect(service.handInferencePausedByHeat, isFalse);
      expect(service.sampleTrackedHands()?.right?.captureTimestampMicros, nowUs - 14000);
    },
  );
}

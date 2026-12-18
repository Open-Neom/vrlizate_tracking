import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vrlizate/vrlizate.dart' show VrPinchFinger;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

class _Replay extends VrDesktopBeaconClient {
  final input = StreamController<VrTriNodeDepthSolution>.broadcast(sync: true);
  @override
  Stream<VrTriNodeDepthSolution> get solutions => input.stream;
  @override
  bool get isConnected => true;
  @override
  void dispose() {
    input.close();
    super.dispose();
  }
}

class _Visor extends VrSpatialTrackingService {
  _Visor(int Function() now)
    : super(observeLifecycle: false, monotonicMicroseconds: now);
  late final _replay = _Replay();
  @override
  _Replay get beaconClient => _replay;
}

class _Camera implements VrDesktopVisionPlatform {
  final controller = StreamController<VrDesktopVisionFrame>.broadcast(
    sync: true,
  );
  @override
  Stream<VrDesktopVisionFrame> get frames => controller.stream;
  @override
  Future<bool> isSupported() async => true;
  @override
  Future<Map<String, dynamic>?> readCapabilities() async => null;
  @override
  Future<bool> startCapture() async => true;
  @override
  Future<void> stopCapture() async {}
}

VrDesktopVisionFrame _frame(
  int ts, {
  bool left = true,
  bool right = true,
  int age = 26000,
}) => VrDesktopVisionFrame.fromPlatformMap({
  'status': 'ok',
  'timestampMicros': ts,
  'captureAgeUs': age,
  'nose': {'c': .96, 'u': .5, 'v': .3},
  'leftShoulder': {'c': .96, 'u': .62, 'v': .45},
  'rightShoulder': {'c': .96, 'u': .38, 'v': .45},
  if (left) ...{
    'leftWrist': {'c': .96, 'u': .6, 'v': .42},
    'leftIndexExtended': true,
    'leftPinchStrengths': {'middle': .9},
  },
  if (right) ...{
    'rightWrist': {'c': .96, 'u': .4, 'v': .42},
    'rightIndexExtended': false,
    'rightPinchStrengths': {'ring': .94},
  },
})!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const key = [1, 2, 3];
  const webcam = VrTriNodeDepthSolution.modalityWebcamAi;
  VrTriNodeDepthSolution? decode(Uint8List bytes) =>
      VrDesktopBeaconWire.decodeBeaconState(sessionKey: key, datagram: bytes);
  late VrTriNodeDepthSolver solver;
  setUp(() => solver = VrTriNodeDepthSolver());
  VrTriNodeDepthSolution solve(
    int ts, {
    bool left = true,
    bool right = true,
    int mask = webcam,
  }) => solver.solve(
    nowMicros: ts,
    visionCaptureUs: ts - 26000,
    vision: _frame(ts, left: left, right: right),
    activeModalitiesMask: mask,
  );

  test('legacy playback preserves queue delay and rejects stale contacts', () {
    var now = 1000000;
    final visor = _Visor(() => now);
    addTearDown(visor.dispose);
    void legacy(int stamp) => visor.beaconClient.input.add(
      decode(
        VrDesktopBeaconWire.encodeBeaconState(
          sessionKey: key,
          solution: solve(stamp),
        ),
      )!,
    );
    legacy(5000000);
    expect(visor.sampleTrackedHands()!.right!.isPinching, isFalse);
    now += 50000;
    legacy(5050000);
    final hand = visor.sampleTrackedHands()!.right!;
    expect(hand.isPinching, isTrue);
    expect(hand.canHoldPinch, isFalse);
    // Only 50 ms elapsed on Faro, but it took 400 ms to reach the visor.
    now += 400000;
    legacy(5100000);
    final delayed = visor.sampleTrackedHands()!.right!;
    expect(delayed.isPinching, isFalse);
    expect(delayed.holdCaptureTimestampMicros, -1);
  });

  test(
    'VRB1 signs both timestamps and index states only after negotiation',
    () {
      final sol = solve(100000);
      final legacy = VrDesktopBeaconWire.encodeBeaconState(
        sessionKey: key,
        solution: sol,
      );
      expect(legacy, hasLength(140));
      final unknown = decode(legacy)!.toTrackedHandsSnapshot().right!;
      expect(unknown.indexExtended, isNull);
      expect(unknown.canHoldPinch, isFalse);
      final bytes = VrDesktopBeaconWire.encodeBeaconState(
        sessionKey: key,
        solution: sol,
        visorClockOffsetUs: 5000000,
      );
      expect(bytes, hasLength(157));
      final hands = decode(bytes)!.toTrackedHandsSnapshot();
      expect(hands.left!.captureTimestampMicros, 5074000);
      expect(hands.left!.isIndexAiming, isTrue);
      expect(hands.left!.canHoldPinch, isFalse);
      expect(hands.right!.canHoldPinch, isTrue);
      expect(hands.right!.activePinchFinger, VrPinchFinger.ringFinger);
      for (final index in [124, 132, 140]) {
        final modified = Uint8List.fromList(bytes);
        modified[index] ^= 1;
        expect(decode(modified), isNull);
      }
      expect(decode(Uint8List.sublistView(bytes, 0, 156)), isNull);
    },
  );

  test('a hidden wrist and a duplicate cannot renew their own pinch', () {
    solve(100000);
    final partial = solve(150000, left: false);
    expect(partial.leftHandCapture, isNull);
    expect(partial.rightHandCapture?.timestampMicros, 124000);
    final bytes = VrDesktopBeaconWire.encodeBeaconState(
      sessionKey: key,
      solution: partial,
      visorClockOffsetUs: 20000,
    );
    final copy = decode(bytes)!;
    expect(copy.leftHandCapture, isNull);
    expect(copy.rightHandCapture?.timestampMicros, 144000);
    expect(solve(150000).hasHandTiming, isFalse);
    expect(
      solve(
        200000,
        mask: webcam | VrTriNodeDepthSolution.modalitySyntheticAssist,
      ).hasHandTiming,
      isFalse,
    );
  });

  test(
    'only distinct, recent bilateral observations allow camera handover',
    () {
      final bridge = VrDesktopAutonomousBridgeEngine();
      bool offload(
        VrTriNodeDepthSolution solution,
        int now, {
        bool connected = true,
      }) => bridge
          .evaluate(
            nowMicros: now,
            stationName: 'Faro',
            visorConnected: connected,
            solution: solution,
          )
          .offloadJoystickVisionToDesktop;
      expect(
        offload(solve(100000, left: false, right: false), 100000),
        isFalse,
      );
      final single = solve(150000);
      expect(offload(single, 150000), isFalse);
      expect(offload(single, 165000), isFalse);
      expect(offload(solve(200000), 200000), isTrue);
      expect(offload(solve(250000, right: false), 250000), isFalse);
      expect(offload(solve(300000), 300000), isFalse);
      final second = solve(350000);
      expect(offload(second, 350000), isTrue);
      expect(offload(second, 600000), isFalse);
      expect(offload(solve(650000), 650000), isFalse);
      expect(offload(solve(700000), 700000, connected: false), isFalse);
      expect(offload(solve(750000), 750000), isFalse);
    },
  );

  test(
    'loopback maps camera latency into the visor clock and drops stale frames',
    () async {
      final camera = _Camera();
      final clock = Stopwatch()..start();
      int visorClock() => 3000000 + clock.elapsedMicroseconds;
      final station =
          VrDesktopBeaconStation(
              visionPlatform: camera,
              discoveryPort: 0,
              bindPort: 0,
              enableMediaVault: false,
              monotonicMicroseconds: () => 80000000 + clock.elapsedMicroseconds,
            )
            ..setSyntheticAssistEnabled(false)
            ..setCastToDesktopEnabled(false);
      final service = VrSpatialTrackingService(
        observeLifecycle: false,
        monotonicMicroseconds: visorClock,
      );
      addTearDown(() async {
        service.dispose();
        await station.stop();
        station.dispose();
        await camera.controller.close();
      });
      await station.start(enableWebcam: true);
      final client = service.beaconClient..onInviteAuthenticated = null;
      expect(
        await client.connect(
          stationId: station.stationId,
          host: '127.0.0.1',
          port: station.boundPort!,
          pin: station.pin,
        ),
        isTrue,
      );
      const timeout = Duration(seconds: 3);
      await client.solutions
          .firstWhere((_) => station.latestVisorFeedback != null)
          .timeout(timeout);
      final event = client.solutions
          .firstWhere((s) => s.hasHandTiming)
          .timeout(timeout);
      camera.controller.add(_frame(1, age: 250000));
      expect(station.isNativeVisionLive, isFalse);
      camera.controller.add(_frame(2));
      final solution = await event;
      final captured = solution.rightHandCapture!.timestampMicros;
      expect(visorClock() - captured, greaterThanOrEqualTo(26000));
      expect(visorClock() - captured, lessThan(250000));
      final hands = service.sampleTrackedHands()!;
      expect(hands.left!.canHoldPinch, isFalse);
      expect(hands.right!.canHoldPinch, isTrue);
      expect(hands.right!.isPinching, isTrue);
      camera.controller.add(_frame(2));
      expect(station.nativeVisionFramesReceived, 1);
      await station.setWebcamEnabled(false);
      expect(station.latestNativeVisionFrame, isNull);
      await client.solutions
          .firstWhere((s) => !s.hasRightHandObservation)
          .timeout(timeout);
      expect(service.sampleTrackedHands()?.right?.isPinching, isNot(true));
    },
  );
}

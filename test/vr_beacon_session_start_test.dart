import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vrlizate/vrlizate.dart'
    show ControllerHand, VrCompactMudraSample;
import 'package:vrlizate_joystick/vrlizate_joystick.dart';
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'loopback pairing alone grants neither offload nor measured distance',
    () async {
      final station =
          VrDesktopBeaconStation(
              bindPort: 0,
              discoveryPort: 0,
              enableMediaVault: false,
            )
            ..setSyntheticAssistEnabled(false)
            ..setAutonomousModeEnabled(false)
            ..setCastToDesktopEnabled(false)
            ..setMonitorFiducialEnabled(false);
      addTearDown(station.dispose);
      await station.start(enableWebcam: false);
      final address = station.pairingInvite!;
      final invite = VrDesktopBeaconPairingInvite(
        stationId: address.stationId,
        stationName: address.stationName,
        host: '127.0.0.1',
        port: address.port,
        pin: address.pin,
      );
      final tracker = VrSpatialTrackingService(observeLifecycle: false);
      addTearDown(tracker.dispose);
      final client = tracker.beaconClient..onInviteAuthenticated = null;
      expect(await client.connectWithInvite(invite), isTrue);
      final joystick = await VrBeaconJoystickControllerLink.connect(invite);
      addTearDown(joystick.close);
      const timeout = Duration(seconds: 3);
      // Check the very first state, even if a later directive corrects it.
      final initial = await joystick.messages
          .map(VrDesktopBridgeState.tryParseMessage)
          .firstWhere((state) => state != null)
          .timeout(timeout);
      expect(initial!.stationConnected, isTrue);
      expect(initial.visionOffloadedToDesktop, isFalse);
      expect(initial.castOffloadedToDesktop, isFalse);
      expect(
        station.isVisorConnected && station.isDirectJoystickConnected,
        isTrue,
      );
      final solution = await client.solutions.first.timeout(timeout);
      expect(solution.hasValidSpatialObservation, isFalse);
      expect(solution.hasFreshHandCapture, isFalse);
      expect(tracker.sampleTrackedHands()?.hasTrackedHand, isNot(true));
      expect(tracker.statusText, contains('Sin observación reciente'));
      expect(tracker.statusText, isNot(matches(RegExp(r'\d([.,]\d+)? m\b'))));
    },
  );

  test(
    'oversized preview yields to both compact 21-point hand observations',
    () async {
      const now = 170000000;
      final vision = VrJoystickCameraVisionService(
        monotonicMicroseconds: () => now,
      );
      addTearDown(vision.dispose);
      await vision.setHandDetectionEnabled(true);
      vision.noteVisorClock(230000000);
      vision.ingestSyntheticMiniFrame(
        Uint8List(
          VrJoystickCameraVisionService.gridWidth *
              VrJoystickCameraVisionService.gridHeight,
        ),
        role: VrJoystickConstants.cameraRoleFront,
      );
      vision.ingestHandResultForTesting({
        'status': 'ok',
        'handsStatus': 'ok',
        'hands': [
          for (final (side, x) in [
            (ControllerHand.left, .3),
            (ControllerHand.right, .7),
          ])
            {
              'handedness': side.name,
              'score': .95,
              'landmarks': [
                {'x': x, 'y': .6, 'z': 0.0},
                for (var finger = -2; finger <= 2; finger++)
                  for (var joint = 0; joint < 4; joint++)
                    {'x': x + finger * .03, 'y': .5 - joint * .03, 'z': 0.0},
              ],
            },
        ],
      }, capturedAtUs: now);
      final full = vision.buildVisionTelemetryPayload()!;
      final compact = vision.buildVisionTelemetryPayload(
        includeMiniFrame: false,
      )!;
      const limit = VrDesktopBeaconWire.maxRelayPayloadBytes;
      const kind = VrDesktopBeaconWire.joystickControllerFrameKind;
      final key = List.filled(32, 17);
      Uint8List? encode(Map<String, Object?> fields) =>
          VrDesktopBeaconWire.encodeAuthenticatedRelayFrame(
            kind: kind,
            key: key,
            frame: jsonEncode(fields),
          );
      expect(utf8.encode(jsonEncode(full)).length, greaterThan(limit));
      final packet = encode(full)!;
      expect(packet, orderedEquals(encode(compact)!));
      final decoded = VrDesktopBeaconWire.decodeAuthenticatedRelayFrame(
        expectedKind: kind,
        key: key,
        datagram: packet,
      );
      final fields = jsonDecode(decoded as String) as Map<String, dynamic>;
      expect(fields, equals(compact));
      for (final (side, field) in [
        (ControllerHand.left, VrJoystickConstants.fieldLeftMudraWire),
        (ControllerHand.right, VrJoystickConstants.fieldRightMudraWire),
      ]) {
        final observation = VrCompactMudraSample.tryParseWire(fields[field])!;
        expect(observation.hand, side);
        expect(observation.hasDetailedDigits, isTrue);
      }
      expect(encode({...full, VrJoystickConstants.fieldType: 'other'}), isNull);
      expect(
        encode({
          ...full,
          VrJoystickConstants.fieldJoystickMiniFrame: 'x' * (limit * 2),
        }),
        isNull,
      );
      expect(encode({...compact, 'extra': 'x' * limit}), isNull);
    },
  );
}

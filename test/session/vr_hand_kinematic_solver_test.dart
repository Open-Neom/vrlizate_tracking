import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart'
    show ControllerHand, VrHandLandmarks21;
import 'package:vrlizate_scene/vrlizate_scene.dart' show VrRoomDepthGrid;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

/// Builds an anatomically realistic 21-point open right hand in MediaPipe
/// metric world coordinates (`+X` right, `+Y` down, `+Z` into scene, palm ~9 cm).
List<vm.Vector3> _buildMetricHand({
  ControllerHand hand = ControllerHand.right,
  double palmMeters = 0.090,
  double indexHyperBackMeters = 0.0,
  double indexTipStretchFactor = 1.0,
  double jitterMeters = 0.0,
  int seed = 0,
}) {
  final sign = hand == ControllerHand.right ? 1.0 : -1.0;
  final rng = math.Random(seed);
  vm.Vector3 j(double x, double y, double z) {
    if (jitterMeters <= 0) return vm.Vector3(x, y, z);
    return vm.Vector3(
      x + (rng.nextDouble() * 2 - 1) * jitterMeters,
      y + (rng.nextDouble() * 2 - 1) * jitterMeters,
      z + (rng.nextDouble() * 2 - 1) * jitterMeters,
    );
  }

  final pts = List<vm.Vector3>.filled(21, vm.Vector3.zero());
  pts[0] = j(0.0, 0.0, 0.0);

  // Thumb
  pts[1] = j(sign * 0.30 * palmMeters, -0.22 * palmMeters, 0.0);
  pts[2] = j(sign * 0.56 * palmMeters, -0.44 * palmMeters, 0.0);
  pts[3] = j(sign * 0.74 * palmMeters, -0.66 * palmMeters, 0.0);
  pts[4] = j(sign * 0.88 * palmMeters, -0.84 * palmMeters, 0.0);

  // Index (MCP -> PIP -> DIP -> TIP)
  pts[5] = j(sign * 0.28 * palmMeters, -0.96 * palmMeters, 0.0);
  pts[6] = j(sign * 0.28 * palmMeters, -1.42 * palmMeters, 0.0);
  pts[7] = j(
    sign * 0.28 * palmMeters,
    -1.70 * palmMeters,
    indexHyperBackMeters,
  );
  pts[8] = j(
    sign * 0.28 * palmMeters,
    -1.70 * palmMeters - (0.24 * palmMeters * indexTipStretchFactor),
    indexHyperBackMeters * 1.8,
  );

  // Middle
  pts[9] = j(0.0, -1.00 * palmMeters, 0.0);
  pts[10] = j(0.0, -1.50 * palmMeters, 0.0);
  pts[11] = j(0.0, -1.82 * palmMeters, 0.0);
  pts[12] = j(0.0, -2.06 * palmMeters, 0.0);

  // Ring
  pts[13] = j(-sign * 0.24 * palmMeters, -0.94 * palmMeters, 0.0);
  pts[14] = j(-sign * 0.24 * palmMeters, -1.40 * palmMeters, 0.0);
  pts[15] = j(-sign * 0.24 * palmMeters, -1.68 * palmMeters, 0.0);
  pts[16] = j(-sign * 0.24 * palmMeters, -1.90 * palmMeters, 0.0);

  // Pinky
  pts[17] = j(-sign * 0.48 * palmMeters, -0.80 * palmMeters, 0.0);
  pts[18] = j(-sign * 0.48 * palmMeters, -1.16 * palmMeters, 0.0);
  pts[19] = j(-sign * 0.48 * palmMeters, -1.38 * palmMeters, 0.0);
  pts[20] = j(-sign * 0.48 * palmMeters, -1.56 * palmMeters, 0.0);

  return pts;
}

List<vm.Vector3> _toNormalized(List<vm.Vector3> world) {
  return world
      .map(
        (p) => vm.Vector3(
          (0.5 + p.x * 1.8).clamp(0.05, 0.95),
          (0.65 + p.y * 1.8).clamp(0.05, 0.95),
          p.z,
        ),
      )
      .toList(growable: false);
}

void main() {
  group('VrHandKinematicSolver (Phase 1: Monado Mercury + HaWoR)', () {
    test(
      'calibration tolerates a change in apparent palm scale during contact',
      () {
        final solver = VrHandKinematicSolver();
        for (var i = 0; i < 180; i++) {
          final hand = _buildMetricHand(
            palmMeters: i < 20 || i >= 100 ? .056 : .124,
            indexTipStretchFactor: i < 20 ? 1 : 4,
          );
          final sample = solver.stabilizeObserved(
            hand: ControllerHand.right,
            timestampMicros: (i + 1) * 33333,
            rawLandmarks21Normalized: _toNormalized(hand),
            rawWorldLandmarks21: hand,
            rawHeadRelativeMeters: vm.Vector3(.1, 0, -.45),
            rawPinchTipHeadRelativeMeters: vm.Vector3(.12, 0, -.42),
            confidence: .92,
          );
          expect(
            sample.worldLandmarks21!.every((p) => p.length.isFinite),
            isTrue,
          );
        }
      },
    );

    test('One-Euro per-joint filter suppresses static tip jitter > 55%', () {
      final solver = VrHandKinematicSolver();
      final rawTips = <vm.Vector3>[];
      final filteredTips = <vm.Vector3>[];

      for (var frame = 0; frame < 40; frame++) {
        final world = _buildMetricHand(jitterMeters: 0.008, seed: 100 + frame);
        final norm = _toNormalized(world);
        final out = solver.stabilizeObserved(
          hand: ControllerHand.right,
          timestampMicros: (frame + 1) * 33333,
          rawLandmarks21Normalized: norm,
          rawWorldLandmarks21: world,
          rawHeadRelativeMeters: vm.Vector3(0.12, -0.08, -0.45),
          rawPinchTipHeadRelativeMeters: vm.Vector3(0.14, -0.06, -0.43),
          confidence: 0.92,
        );
        if (frame >= 10) {
          rawTips.add(world[8]);
          filteredTips.add(out.worldLandmarks21![8]);
        }
      }

      double rms(List<vm.Vector3> pts) {
        final mean = pts.reduce((a, b) => a + b) / pts.length.toDouble();
        var sumSq = 0.0;
        for (final p in pts) {
          sumSq += (p - mean).length2;
        }
        return math.sqrt(sumSq / pts.length);
      }

      final rawRms = rms(rawTips);
      final filtRms = rms(filteredTips);
      expect(filtRms, lessThan(rawRms * 0.45));
    });

    test('calibrates palm/bone scale and repairs stretched outlier phalanx', () {
      final solver = VrHandKinematicSolver();
      // Warm up bone-length calibration on clean frames (~9 cm palm).
      for (var i = 0; i < 12; i++) {
        final clean = _buildMetricHand(palmMeters: 0.090);
        solver.stabilizeObserved(
          hand: ControllerHand.right,
          timestampMicros: (i + 1) * 33333,
          rawLandmarks21Normalized: _toNormalized(clean),
          rawWorldLandmarks21: clean,
          rawHeadRelativeMeters: vm.Vector3(0.10, -0.10, -0.45),
          rawPinchTipHeadRelativeMeters: vm.Vector3(0.12, -0.08, -0.43),
          confidence: 0.94,
        );
      }

      // Inject a massive 3.5x stretched index-tip outlier frame.
      final corrupted = _buildMetricHand(
        palmMeters: 0.090,
        indexTipStretchFactor: 3.5,
      );
      final out = solver.stabilizeObserved(
        hand: ControllerHand.right,
        timestampMicros: 13 * 33333,
        rawLandmarks21Normalized: _toNormalized(corrupted),
        rawWorldLandmarks21: corrupted,
        rawHeadRelativeMeters: vm.Vector3(0.10, -0.10, -0.45),
        rawPinchTipHeadRelativeMeters: vm.Vector3(0.12, -0.08, -0.43),
        confidence: 0.60,
      );

      final rawBoneLen = (corrupted[8] - corrupted[7]).length;
      final repairedBoneLen =
          (out.worldLandmarks21![8] - out.worldLandmarks21![7]).length;
      expect(rawBoneLen, greaterThan(0.06));
      expect(repairedBoneLen, lessThan(0.036));
      expect(out.diagnostics.repairedBoneOutliers, greaterThanOrEqualTo(1));
    });

    test('clamps impossible dorsal hyper-extension while preserving normal palm', () {
      final solver = VrHandKinematicSolver();
      // For right hand with palm facing viewer (-Z palmar), dorsal is +Z.
      final hyper = _buildMetricHand(
        hand: ControllerHand.right,
        indexHyperBackMeters: 0.035,
      );
      final out = solver.stabilizeObserved(
        hand: ControllerHand.right,
        timestampMicros: 33333,
        rawLandmarks21Normalized: _toNormalized(hyper),
        rawWorldLandmarks21: hyper,
        rawHeadRelativeMeters: vm.Vector3(0.10, -0.10, -0.45),
        rawPinchTipHeadRelativeMeters: vm.Vector3(0.12, -0.08, -0.43),
        confidence: 0.90,
      );

      expect(out.diagnostics.hyperExtensionClamps, greaterThanOrEqualTo(1));
      // Distal joint Z must be pulled significantly closer to neutral palm plane.
      expect(out.worldLandmarks21![7].z, lessThan(hyper[7].z * 0.55));
    });

    test('HaWoR world-space decoupling avoids phantom velocity on head yaw', () {
      final solver = VrHandKinematicSolver();
      final worldHandPos = vm.Vector3(0.0, 1.50, -0.45);
      final headPos = vm.Vector3(0.0, 1.60, 0.0);
      final clean = _buildMetricHand();
      final norm = _toNormalized(clean);

      VrStabilizedHand21? last;
      for (var i = 0; i < 20; i++) {
        // Rotate head smoothly by 45 degrees while hand remains fixed in world!
        final yaw = (i / 19.0) * (math.pi / 4.0);
        final headRot = vm.Quaternion.axisAngle(vm.Vector3(0, 1, 0), yaw);
        final headRel = headRot.conjugated().rotated(worldHandPos - headPos);
        last = solver.stabilizeObserved(
          hand: ControllerHand.right,
          timestampMicros: (i + 1) * 33333,
          rawLandmarks21Normalized: norm,
          rawWorldLandmarks21: clean,
          rawHeadRelativeMeters: headRel,
          rawPinchTipHeadRelativeMeters: headRel + vm.Vector3(0.02, 0.02, 0.0),
          confidence: 0.92,
          headPosition: headPos,
          headOrientation: headRot,
        );
      }

      expect(last!.diagnostics.worldSpaceStabilized, isTrue);
      // Hand is stationary in world space, so world velocity must be ~0!
      expect(last.worldVelocityMetersPerSec.length, lessThan(0.03));
    });

    test('short FOV-edge motion infiller bridges <= 180 ms dropout then expires', () {
      final solver = VrHandKinematicSolver(maxInfillSeconds: 0.18);
      final clean = _buildMetricHand();
      final norm = _toNormalized(clean);
      final headPos = vm.Vector3(0.0, 1.60, 0.0);
      final headRot = vm.Quaternion.identity();

      // Move right hand steadily to the right (+0.20 m/s) for 8 frames.
      for (var i = 0; i < 8; i++) {
        final tUs = (i + 1) * 33333;
        final pos = vm.Vector3(0.05 + i * 0.0067, -0.05, -0.45);
        solver.stabilizeObserved(
          hand: ControllerHand.right,
          timestampMicros: tUs,
          rawLandmarks21Normalized: norm,
          rawWorldLandmarks21: clean,
          rawHeadRelativeMeters: pos,
          rawPinchTipHeadRelativeMeters: pos,
          confidence: 0.90,
          headPosition: headPos,
          headOrientation: headRot,
        );
      }

      // 80 ms after dropout -> smoothly infilled with decaying confidence.
      final bridged = solver.infillIfDropout(
        hand: ControllerHand.right,
        nowMicros: 8 * 33333 + 80000,
        headPosition: headPos,
        headOrientation: headRot,
      );
      expect(bridged, isNotNull);
      expect(bridged!.isInfilled, isTrue);
      expect(bridged.diagnostics.infillerActive, isTrue);
      expect(bridged.confidence, inInclusiveRange(0.35, 0.85));

      // 220 ms after dropout (> 180 ms) -> cleanly expires.
      final expired = solver.infillIfDropout(
        hand: ControllerHand.right,
        nowMicros: 8 * 33333 + 220000,
        headPosition: headPos,
        headOrientation: headRot,
      );
      expect(expired, isNull);
    });

    test('VrDualDeviceHandFusionEngine fuses per-hand ARCore depth and grid', () {
      final fusion = VrDualDeviceHandFusionEngine();
      final world = _buildMetricHand();
      final norm = _toNormalized(world);

      // Direct per-hand ARCore depth at 0.36 m overrides optical estimate.
      final handWithDirectDepth = VrHandLandmarks21(
        hand: ControllerHand.right,
        landmarks: norm,
        worldLandmarks: world,
        confidence: 0.92,
        timestampMicros: 100000,
        measuredPalmDepthMeters: 0.36,
        measuredPinchDepthMeters: 0.34,
      );
      fusion.updateVisorLandmarkedHands(
        timestampMicros: 100000,
        hands: [handWithDirectDepth],
        depthGrid: VrRoomDepthGrid.fromMillimeters(
          width: 4,
          height: 4,
          depthsMm: List<int>.filled(16, 1800), // Far room wall
          timestampMicros: 100000,
        ),
      );
      final snap = fusion.sampleFusedHands(nowMicros: 100000);
      expect(snap?.right, isNotNull);
      expect(snap!.right!.palmDepthMeters, closeTo(0.38, 0.10));
      expect(snap.right!.worldLandmarks21, isNotNull);
    });

    test(
      'P0-1: empty visor hands triggers 180 ms infill with pinch decay, expires cleanly, and reset() clears solver',
      () {
        final fusion = VrDualDeviceHandFusionEngine();
        final world = _buildMetricHand();
        // Build an anatomically plausible thumb-index pinch (valid bone lengths)
        // where thumb tip (4) and index tip (8) meet cleanly in front of palm.
        final p = 0.090;
        world[2] = vm.Vector3(0.42 * p, -0.50 * p, -0.10 * p);
        world[3] = vm.Vector3(0.36 * p, -0.78 * p, -0.22 * p);
        world[4] = vm.Vector3(0.28 * p, -1.04 * p, -0.32 * p);
        world[6] = vm.Vector3(0.28 * p, -1.26 * p, -0.26 * p);
        world[7] = vm.Vector3(0.28 * p, -1.16 * p, -0.34 * p);
        world[8] = vm.Vector3(0.28 * p, -1.05 * p, -0.32 * p);
        final norm = _toNormalized(world);

        final hand = VrHandLandmarks21(
          hand: ControllerHand.right,
          landmarks: norm,
          worldLandmarks: world,
          confidence: 0.92,
          timestampMicros: 100000,
        );
        fusion.updateVisorLandmarkedHands(
          timestampMicros: 100000,
          hands: [hand],
        );
        final active = fusion.sampleFusedHands(nowMicros: 100000);
        expect(active?.right, isNotNull);
        final initialPinch = active!.right!.pinchStrength;
        expect(initialPinch, greaterThan(0.75));
        expect(fusion.hasInfilledHand, isFalse);

        // Empty list 60 ms later (simulating ARCore unified empty hands frame):
        // infiller activates and decays pinch strength smoothly.
        fusion.updateVisorLandmarkedHands(
          timestampMicros: 160000,
          hands: const [],
        );
        expect(fusion.hasInfilledHand, isTrue);
        final infilled = fusion.sampleFusedHands(nowMicros: 160000);
        expect(infilled?.right, isNotNull);
        expect(infilled!.right!.pinchStrength, lessThan(initialPinch));

        // 240 ms after last real observation (> 180 ms): infiller expires cleanly.
        fusion.updateVisorLandmarkedHands(
          timestampMicros: 340000,
          hands: const [],
        );
        expect(fusion.hasInfilledHand, isFalse);
        expect(fusion.sampleFusedHands(nowMicros: 340000), isNull);

        // Re-seed and verify reset() wipes kinematicSolver state too!
        fusion.updateVisorLandmarkedHands(
          timestampMicros: 400000,
          hands: [hand],
        );
        fusion.reset();
        expect(fusion.hasInfilledHand, isFalse);
        expect(
          fusion.kinematicSolver.infillIfDropout(
            hand: ControllerHand.right,
            nowMicros: 450000,
          ),
          isNull,
        );
      },
    );
  });
}

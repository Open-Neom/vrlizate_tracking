import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart' show ControllerHand, OneEuroFilter;

/// Diagnostic snapshot emitted by [VrHandKinematicSolver] describing anatomical
/// repairs, calibrated scale, and world-space motion infilling.
@immutable
final class VrHandKinematicDiagnostics {
  const VrHandKinematicDiagnostics({
    required this.calibratedPalmScaleMeters,
    required this.repairedBoneOutliers,
    required this.hyperExtensionClamps,
    required this.infillerActive,
    required this.worldSpaceStabilized,
  });

  static const VrHandKinematicDiagnostics empty = VrHandKinematicDiagnostics(
    calibratedPalmScaleMeters: 0.088,
    repairedBoneOutliers: 0,
    hyperExtensionClamps: 0,
    infillerActive: false,
    worldSpaceStabilized: false,
  );

  final double calibratedPalmScaleMeters;
  final int repairedBoneOutliers;
  final int hyperExtensionClamps;
  final bool infillerActive;
  final bool worldSpaceStabilized;
}

/// Stabilized, anatomically constrained output for a single 21-point hand.
@immutable
final class VrStabilizedHand21 {
  const VrStabilizedHand21({
    required this.hand,
    required this.landmarks21Normalized,
    required this.worldLandmarks21,
    required this.headRelativeMeters,
    required this.pinchTipHeadRelativeMeters,
    required this.worldVelocityMetersPerSec,
    required this.confidence,
    required this.isInfilled,
    required this.diagnostics,
  });

  final ControllerHand hand;
  final List<vm.Vector3> landmarks21Normalized;
  final List<vm.Vector3>? worldLandmarks21;
  final vm.Vector3 headRelativeMeters;
  final vm.Vector3 pinchTipHeadRelativeMeters;
  final vm.Vector3 worldVelocityMetersPerSec;
  final double confidence;
  final bool isInfilled;
  final VrHandKinematicDiagnostics diagnostics;
}

final class _BoneSpec {
  const _BoneSpec(this.parent, this.child, this.minRatio, this.maxRatio);

  final int parent;
  final int child;
  final double minRatio;
  final double maxRatio;
}

final class _SingleHandKinematicState {
  _SingleHandKinematicState({
    required this.hand,
    required double worldMinCutoff,
    required double worldBeta,
    required double normMinCutoff,
    required double normBeta,
    required double poseMinCutoff,
    required double poseBeta,
  }) : worldJointFilters = List<OneEuroFilter>.generate(
         21,
         (_) => OneEuroFilter(
           minCutoff: worldMinCutoff,
           beta: worldBeta,
           dCutoff: 1.5,
         ),
         growable: false,
       ),
       normJointFilters = List<OneEuroFilter>.generate(
         21,
         (_) => OneEuroFilter(
           minCutoff: normMinCutoff,
           beta: normBeta,
           dCutoff: 1.5,
         ),
         growable: false,
       ),
       worldRootFilter = OneEuroFilter(
         minCutoff: poseMinCutoff,
         beta: poseBeta,
         dCutoff: 1.6,
       ),
       worldPinchFilter = OneEuroFilter(
         minCutoff: poseMinCutoff + 0.4,
         beta: poseBeta + 0.12,
         dCutoff: 1.6,
       );

  final ControllerHand hand;
  final List<OneEuroFilter> worldJointFilters;
  final List<OneEuroFilter> normJointFilters;
  final OneEuroFilter worldRootFilter;
  final OneEuroFilter worldPinchFilter;

  double? calibratedPalmScaleMeters;
  final List<double?> calibratedBoneLengths = List<double?>.filled(20, null);

  int lastObservedMicros = -1;
  vm.Vector3? lastWorldPos;
  vm.Vector3? lastWorldPinchOffset;
  vm.Vector3 worldVelocity = vm.Vector3.zero();
  List<vm.Vector3>? lastNormLandmarks;
  List<vm.Vector3>? lastWorldLandmarks;
  double lastConfidence = 0.0;
  VrHandKinematicDiagnostics lastDiagnostics = VrHandKinematicDiagnostics.empty;

  void reset() {
    for (final f in worldJointFilters) {
      f.reset();
    }
    for (final f in normJointFilters) {
      f.reset();
    }
    worldRootFilter.reset();
    worldPinchFilter.reset();
    lastObservedMicros = -1;
    lastWorldPos = null;
    lastWorldPinchOffset = null;
    worldVelocity = vm.Vector3.zero();
    lastNormLandmarks = null;
    lastWorldLandmarks = null;
    lastConfidence = 0.0;
    lastDiagnostics = VrHandKinematicDiagnostics.empty;
  }
}

/// Real-time 21-point hand kinematic solver & world-space stabilizer inspired
/// by **Monado Mercury** (`hg_hand_size_opt` + per-joint One-Euro) and
/// **HaWoR** (head-motion world-space decoupling + short FOV-edge infiller).
///
/// Operates in pure Dart with zero external native dependencies and deterministic
/// monotonic timestamps so both live 60–90 Hz AR/VR pipelines and `< 2 s` unit
/// replay tests get identical numerical behavior.
class VrHandKinematicSolver {
  VrHandKinematicSolver({
    this.maxInfillSeconds = 0.18,
    this.worldJointMinCutoff = 2.0,
    this.worldJointBeta = 3.2,
    this.normJointMinCutoff = 2.2,
    this.normJointBeta = 0.35,
    this.poseMinCutoff = 2.6,
    this.poseBeta = 1.4,
  }) : _left = _SingleHandKinematicState(
         hand: ControllerHand.left,
         worldMinCutoff: worldJointMinCutoff,
         worldBeta: worldJointBeta,
         normMinCutoff: normJointMinCutoff,
         normBeta: normJointBeta,
         poseMinCutoff: poseMinCutoff,
         poseBeta: poseBeta,
       ),
       _right = _SingleHandKinematicState(
         hand: ControllerHand.right,
         worldMinCutoff: worldJointMinCutoff,
         worldBeta: worldJointBeta,
         normMinCutoff: normJointMinCutoff,
         normBeta: normJointBeta,
         poseMinCutoff: poseMinCutoff,
         poseBeta: poseBeta,
       );

  /// Maximum duration (seconds) to smoothly bridge a brief MediaPipe dropout
  /// (e.g., hand crossing FOV border or inter-hand occlusion).
  final double maxInfillSeconds;
  final double worldJointMinCutoff;
  final double worldJointBeta;
  final double normJointMinCutoff;
  final double normJointBeta;
  final double poseMinCutoff;
  final double poseBeta;

  final _SingleHandKinematicState _left;
  final _SingleHandKinematicState _right;

  /// Canonical MediaPipe 21-joint parent→child kinematic tree with physiological
  /// bone length bounds expressed as ratios of palm baseline `‖wrist(0)→mMCP(9)‖`.
  static const List<_BoneSpec> _boneTree = <_BoneSpec>[
    // Thumb chain (indices 0..3)
    _BoneSpec(0, 1, 0.24, 0.52),
    _BoneSpec(1, 2, 0.22, 0.52),
    _BoneSpec(2, 3, 0.18, 0.46),
    _BoneSpec(3, 4, 0.16, 0.42),
    // Index chain (indices 4..7)
    _BoneSpec(0, 5, 0.78, 1.18),
    _BoneSpec(5, 6, 0.32, 0.62),
    _BoneSpec(6, 7, 0.18, 0.42),
    _BoneSpec(7, 8, 0.14, 0.36),
    // Middle chain (indices 8..11)
    _BoneSpec(0, 9, 0.90, 1.10),
    _BoneSpec(9, 10, 0.36, 0.66),
    _BoneSpec(10, 11, 0.20, 0.44),
    _BoneSpec(11, 12, 0.15, 0.36),
    // Ring chain (indices 12..15)
    _BoneSpec(0, 13, 0.76, 1.14),
    _BoneSpec(13, 14, 0.32, 0.62),
    _BoneSpec(14, 15, 0.18, 0.42),
    _BoneSpec(15, 16, 0.14, 0.36),
    // Pinky chain (indices 16..19)
    _BoneSpec(0, 17, 0.66, 1.06),
    _BoneSpec(17, 18, 0.24, 0.52),
    _BoneSpec(18, 19, 0.14, 0.36),
    _BoneSpec(19, 20, 0.12, 0.32),
  ];

  /// 4 tri-phalangeal finger chains `(mcp, pip, dip, tip)` for hinge guard.
  static const List<(int, int, int, int)> _hingeChains = <(int, int, int, int)>[
    (5, 6, 7, 8),
    (9, 10, 11, 12),
    (13, 14, 15, 16),
    (17, 18, 19, 20),
  ];

  VrHandKinematicDiagnostics diagnosticsFor(ControllerHand hand) =>
      (hand == ControllerHand.left ? _left : _right).lastDiagnostics;

  void reset([ControllerHand? hand]) {
    if (hand == null || hand == ControllerHand.left) _left.reset();
    if (hand == null || hand == ControllerHand.right) _right.reset();
  }

  /// Stabilizes one observed 21-point hand with:
  /// 1. Monado-Mercury-style online bone-length calibration & outlier repair,
  /// 2. Anatomical PIP/DIP dorsal hyper-extension clamping,
  /// 3. Per-joint adaptive One-Euro filtering, and
  /// 4. HaWoR-style ARCore 6DoF world-space head-motion decoupling.
  VrStabilizedHand21 stabilizeObserved({
    required ControllerHand hand,
    required int timestampMicros,
    required List<vm.Vector3> rawLandmarks21Normalized,
    List<vm.Vector3>? rawWorldLandmarks21,
    required vm.Vector3 rawHeadRelativeMeters,
    required vm.Vector3 rawPinchTipHeadRelativeMeters,
    required double confidence,
    vm.Vector3? headPosition,
    vm.Quaternion? headOrientation,
  }) {
    assert(rawLandmarks21Normalized.length == 21);
    final state = hand == ControllerHand.left ? _left : _right;
    final hasHeadPose = headPosition != null && headOrientation != null;
    final hPos = headPosition ?? vm.Vector3.zero();
    final hRot = (headOrientation ?? vm.Quaternion.identity()).normalized();
    final invHRot = hRot.conjugated();

    // Reset filter histories cleanly if returning from a long gap (> 600 ms).
    if (state.lastObservedMicros >= 0 &&
        (timestampMicros - state.lastObservedMicros) > 600000) {
      state.reset();
    }

    final sampleTime = DateTime.fromMicrosecondsSinceEpoch(
      timestampMicros > 0 ? timestampMicros : 1,
    );

    // 1. Stabilize normalized 2D/2.5D landmarks via per-joint One-Euro filter.
    final filteredNorm = List<vm.Vector3>.generate(21, (i) {
      return state.normJointFilters[i].filter(
        rawLandmarks21Normalized[i],
        sampleTime,
      );
    }, growable: false);

    // 2. Stabilize isotropic 3D metric worldLandmarks21 with anatomical bone
    //    length enforcement + hyper-extension guard + per-joint One-Euro.
    List<vm.Vector3>? stabilizedWorld;
    var repairedOutliers = 0;
    var hyperClamps = 0;
    if (rawWorldLandmarks21 != null && rawWorldLandmarks21.length == 21) {
      final filteredRawWorld = List<vm.Vector3>.generate(21, (i) {
        return state.worldJointFilters[i].filter(
          rawWorldLandmarks21[i],
          sampleTime,
        );
      }, growable: false);

      final enforced = _enforceAnatomicalKinematics(
        state: state,
        joints: filteredRawWorld,
        confidence: confidence,
      );
      stabilizedWorld = enforced.joints;
      repairedOutliers = enforced.repairedOutliers;
      hyperClamps = enforced.hyperExtensionClamps;
    }

    // 3. HaWoR-style world-space head-motion decoupling: filter root & pinch
    //    position in world coordinates so turning the head does not inject
    //    phantom hand velocity or drift Air Paint strokes.
    final rawWorldPos = hPos + hRot.rotated(rawHeadRelativeMeters);
    final rawWorldPinch = hPos + hRot.rotated(rawPinchTipHeadRelativeMeters);
    final smoothWorldPos = state.worldRootFilter.filter(
      rawWorldPos,
      sampleTime,
    );
    final smoothWorldPinch = state.worldPinchFilter.filter(
      rawWorldPinch,
      sampleTime,
    );

    if (state.lastWorldPos != null && state.lastObservedMicros >= 0) {
      final dtSec = ((timestampMicros - state.lastObservedMicros) / 1e6).clamp(
        0.004,
        0.25,
      );
      final instVel = (smoothWorldPos - state.lastWorldPos!) / dtSec;
      // Reject extreme teleport spikes (> 3.5 m/s) while keeping crisp flicks.
      final speed = instVel.length;
      if (speed > 3.5) {
        instVel.scale(3.5 / speed);
      }
      state.worldVelocity = state.worldVelocity * 0.62 + instVel * 0.38;
    } else {
      state.worldVelocity = vm.Vector3.zero();
    }

    final headRelSmooth = invHRot.rotated(smoothWorldPos - hPos);
    final pinchHeadRelSmooth = invHRot.rotated(smoothWorldPinch - hPos);

    final diag = VrHandKinematicDiagnostics(
      calibratedPalmScaleMeters: state.calibratedPalmScaleMeters ?? 0.088,
      repairedBoneOutliers: repairedOutliers,
      hyperExtensionClamps: hyperClamps,
      infillerActive: false,
      worldSpaceStabilized: hasHeadPose,
    );

    state.lastObservedMicros = timestampMicros;
    state.lastWorldPos = smoothWorldPos.clone();
    state.lastWorldPinchOffset = smoothWorldPinch - smoothWorldPos;
    state.lastNormLandmarks = filteredNorm;
    state.lastWorldLandmarks = stabilizedWorld;
    state.lastConfidence = confidence.clamp(0.0, 1.0);
    state.lastDiagnostics = diag;

    return VrStabilizedHand21(
      hand: hand,
      landmarks21Normalized: List<vm.Vector3>.unmodifiable(filteredNorm),
      worldLandmarks21: stabilizedWorld == null
          ? null
          : List<vm.Vector3>.unmodifiable(stabilizedWorld),
      headRelativeMeters: headRelSmooth,
      pinchTipHeadRelativeMeters: pinchHeadRelSmooth,
      worldVelocityMetersPerSec: state.worldVelocity.clone(),
      confidence: confidence.clamp(0.0, 1.0),
      isInfilled: false,
      diagnostics: diag,
    );
  }

  /// Bridges short (`<= maxInfillSeconds`) MediaPipe hand dropouts by predicting
  /// damped world-space hand motion and re-projecting into the latest ARCore
  /// head frame (HaWoR motion-infiller pattern).
  VrStabilizedHand21? infillIfDropout({
    required ControllerHand hand,
    required int nowMicros,
    vm.Vector3? headPosition,
    vm.Quaternion? headOrientation,
  }) {
    final state = hand == ControllerHand.left ? _left : _right;
    if (state.lastObservedMicros < 0 ||
        state.lastWorldPos == null ||
        state.lastNormLandmarks == null ||
        state.lastConfidence < 0.42) {
      return null;
    }
    final gapSec = (nowMicros - state.lastObservedMicros) / 1e6;
    if (gapSec <= 0.0 || gapSec > maxInfillSeconds) {
      return null;
    }

    final hasHeadPose = headPosition != null && headOrientation != null;
    final hPos = headPosition ?? vm.Vector3.zero();
    final hRot = (headOrientation ?? vm.Quaternion.identity()).normalized();
    final invHRot = hRot.conjugated();

    // Damped integral of velocity: ∫_0^gap v0 * exp(-t/tau) dt = v0 * tau * (1 - exp(-gap/tau)).
    const tau = 0.085;
    final travelFactor = tau * (1.0 - math.exp(-gapSec / tau));
    final predictedWorld =
        state.lastWorldPos! + state.worldVelocity * travelFactor;
    final pinchOffset = state.lastWorldPinchOffset ?? vm.Vector3.zero();
    final predictedPinchWorld = predictedWorld + pinchOffset;

    final headRel = invHRot.rotated(predictedWorld - hPos);
    final pinchHeadRel = invHRot.rotated(predictedPinchWorld - hPos);
    final progress = (gapSec / maxInfillSeconds).clamp(0.0, 1.0);
    final decayedConf = (state.lastConfidence * (1.0 - 0.52 * progress)).clamp(
      0.34,
      0.95,
    );

    final diag = VrHandKinematicDiagnostics(
      calibratedPalmScaleMeters: state.calibratedPalmScaleMeters ?? 0.088,
      repairedBoneOutliers: 0,
      hyperExtensionClamps: 0,
      infillerActive: true,
      worldSpaceStabilized: hasHeadPose,
    );
    state.lastDiagnostics = diag;

    return VrStabilizedHand21(
      hand: hand,
      landmarks21Normalized: List<vm.Vector3>.unmodifiable(
        state.lastNormLandmarks!,
      ),
      worldLandmarks21: state.lastWorldLandmarks == null
          ? null
          : List<vm.Vector3>.unmodifiable(state.lastWorldLandmarks!),
      headRelativeMeters: headRel,
      pinchTipHeadRelativeMeters: pinchHeadRel,
      worldVelocityMetersPerSec: state.worldVelocity * math.exp(-gapSec / tau),
      confidence: decayedConf,
      isInfilled: true,
      diagnostics: diag,
    );
  }

  ({
    List<vm.Vector3> joints,
    int repairedOutliers,
    int hyperExtensionClamps,
  }) _enforceAnatomicalKinematics({
    required _SingleHandKinematicState state,
    required List<vm.Vector3> joints,
    required double confidence,
  }) {
    final out = List<vm.Vector3>.generate(
      21,
      (i) => joints[i].clone(),
      growable: false,
    );

    // Measure instantaneous palm scale ‖wrist(0) → middleMCP(9)‖ (typically 7.5..10.5 cm).
    final rawPalmScale = (joints[9] - joints[0]).length;
    final clampedPalm = rawPalmScale.isFinite
        ? rawPalmScale.clamp(0.055, 0.125)
        : (state.calibratedPalmScaleMeters ?? 0.088);

    if (state.calibratedPalmScaleMeters == null) {
      state.calibratedPalmScaleMeters = clampedPalm;
    } else if (confidence >= 0.65 && rawPalmScale >= 0.055 && rawPalmScale <= 0.125) {
      state.calibratedPalmScaleMeters =
          state.calibratedPalmScaleMeters! * 0.92 + clampedPalm * 0.08;
    }
    final palmScale = state.calibratedPalmScaleMeters!;

    var repairedOutliers = 0;

    // Forward kinematic bone-length rigidification along parent→child chains.
    for (var b = 0; b < _boneTree.length; b++) {
      final spec = _boneTree[b];
      final rawDir = joints[spec.child] - joints[spec.parent];
      final rawLen = rawDir.length;
      final minLen = palmScale * spec.minRatio;
      final maxLen = palmScale * spec.maxRatio;
      final targetMin = spec.child == 9 ? palmScale * 0.96 : minLen;
      final targetMax = spec.child == 9 ? palmScale * 1.04 : maxLen;

      if (rawLen <= 1e-5 || !rawLen.isFinite) {
        final fallbackLen =
            (state.calibratedBoneLengths[b] ?? (0.5 * (targetMin + targetMax)))
                .clamp(targetMin, targetMax);
        out[spec.child] =
            out[spec.parent] + vm.Vector3(0.0, -fallbackLen, 0.0);
        repairedOutliers++;
        continue;
      }

      // Online per-user bone calibration when frame confidence is solid and
      // raw length is anatomically plausible.
      final clampedObserved = rawLen.clamp(targetMin, targetMax);
      final learned = state.calibratedBoneLengths[b];
      if (learned == null) {
        state.calibratedBoneLengths[b] = clampedObserved;
      } else if (confidence >= 0.65 &&
          rawLen >= targetMin &&
          rawLen <= targetMax) {
        state.calibratedBoneLengths[b] = learned * 0.92 + rawLen * 0.08;
      }
      // A new apparent palm size can put last frame's learned length outside
      // today's anatomical range. Intersect the tolerance around a feasible
      // length so a hand approaching a surface never produces an empty range.
      final refLen = state.calibratedBoneLengths[b]!.clamp(targetMin, targetMax);

      // Allow natural foreshortening/pose variation (±16%) around the user's
      // calibrated bone length, while strictly pulling back outliers.
      final softMin = math.max(targetMin, refLen * 0.84);
      final softMax = math.min(targetMax, refLen * 1.16);
      final enforcedLen = rawLen.clamp(softMin, softMax);
      if ((enforcedLen - rawLen).abs() > 0.0025) {
        repairedOutliers++;
      }

      final unitDir = rawDir / rawLen;
      out[spec.child] = out[spec.parent] + unitDir * enforcedLen;
    }

    // Anatomical hinge hyper-extension guard: fingers bend toward the palm side
    // and cannot fold backward past ~18° on PIP/DIP joints.
    var hyperClamps = 0;
    final vIndex = out[5] - out[0];
    final vPinky = out[17] - out[0];
    // Verified in both right-handed 3D (+Y up/+Z toward viewer) and MediaPipe
    // world coords (+X right/+Y down/+Z away):
    //   Right hand: vIndex × vPinky = palmar, so vPinky × vIndex = dorsal.
    //   Left  hand: vIndex × vPinky = dorsal.
    final rawPalmNormal = state.hand == ControllerHand.right
        ? vPinky.cross(vIndex)
        : vIndex.cross(vPinky);
    if (confidence >= 0.50 && rawPalmNormal.length2 > 1e-8) {
      final dorsalDir = rawPalmNormal.normalized();
      // Maximum allowed backward dorsal sine component (~18° hyper-extension).
      const maxDorsalSin = 0.31;

      for (final (mcp, pip, dip, tip) in _hingeChains) {
        hyperClamps += _clampHingeBackbend(
          out: out,
          a: mcp,
          b: pip,
          c: dip,
          dorsalDir: dorsalDir,
          maxDorsalSin: maxDorsalSin,
        );
        hyperClamps += _clampHingeBackbend(
          out: out,
          a: pip,
          b: dip,
          c: tip,
          dorsalDir: dorsalDir,
          maxDorsalSin: maxDorsalSin,
        );
      }
    }

    return (
      joints: out,
      repairedOutliers: repairedOutliers,
      hyperExtensionClamps: hyperClamps,
    );
  }

  /// Prevents child bone `b→c` from bending backward beyond [maxDorsalSin]
  /// relative to parent bone `a→b` along [dorsalDir], while preserving bone length.
  static int _clampHingeBackbend({
    required List<vm.Vector3> out,
    required int a,
    required int b,
    required int c,
    required vm.Vector3 dorsalDir,
    required double maxDorsalSin,
  }) {
    final parentVec = out[b] - out[a];
    final childVec = out[c] - out[b];
    final pLen = parentVec.length;
    final cLen = childVec.length;
    if (pLen < 1e-5 || cLen < 1e-5) return 0;

    final pUnit = parentVec / pLen;
    final cUnit = childVec / cLen;
    // Component of child perpendicular to parent along dorsal direction.
    final cPerp = cUnit - pUnit * cUnit.dot(pUnit);
    final dorsalProj = cPerp.dot(dorsalDir);
    if (dorsalProj <= maxDorsalSin) return 0;

    // Pull excess dorsal bend back to the physiological limit and keep bone length.
    final corrected = (cUnit - dorsalDir * (dorsalProj - maxDorsalSin));
    if (corrected.length2 < 1e-8) return 0;
    corrected.normalize();
    final delta = (out[b] + corrected * cLen) - out[c];
    out[c] = out[b] + corrected * cLen;
    // Propagate rigid shift to distal tip if clamping PIP→DIP.
    if (c == 7 || c == 11 || c == 15 || c == 19) {
      out[c + 1] = out[c + 1] + delta;
    }
    return 1;
  }
}

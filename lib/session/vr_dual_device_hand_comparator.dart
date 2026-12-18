import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart'
    show
        ControllerHand,
        OneEuroFilter,
        VrCompactMudraSample,
        VrVMudraCameraRole,
        VrHandLandmarks21,
        VrHandLandmarks21GestureExt,
        VrHandPosture,
        VrPinchFinger,
        VrPinchTapAndTypeDetector;
import 'package:vrlizate_scene/vrlizate_scene.dart'
    show VrRoomDepthGrid, VrTrackedHandSample, VrTrackedHandsSnapshot;

import 'vr_hand_kinematic_solver.dart';

/// Verified optical field-of-view profile for the Visor's rear world camera.
///
/// Distinguishes hardware Ultra-Wide / Fisheye lenses (e.g. Samsung Galaxy S25
/// Ultra `0.6x` `~120° HFOV`) from standard `~72°` wide lenses using real
/// Camera2 / AVFoundation metadata rather than hardcoded assumptions.
final class VrCameraFovProfile {
  const VrCameraFovProfile({
    required this.horizontalFovDeg,
    required this.verticalFovDeg,
    required this.minZoomRatio,
    required this.maxZoomRatio,
    required this.hasUltraWideFisheye,
    required this.verifiedFromHardware,
    this.cameraId,
  });

  static const VrCameraFovProfile unverifiedStandard = VrCameraFovProfile(
    horizontalFovDeg: 72.0,
    verticalFovDeg: 54.0,
    minZoomRatio: 1.0,
    maxZoomRatio: 1.0,
    hasUltraWideFisheye: false,
    verifiedFromHardware: false,
  );

  final double horizontalFovDeg;
  final double verticalFovDeg;
  final double minZoomRatio;
  final double maxZoomRatio;
  final bool hasUltraWideFisheye;
  final bool verifiedFromHardware;
  final String? cameraId;

  String get badgeLabel {
    final deg = horizontalFovDeg.round();
    if (hasUltraWideFisheye) {
      return 'Fisheye / Ultra-Wide $deg° (${minZoomRatio.toStringAsFixed(1)}x)';
    }
    return verifiedFromHardware
        ? 'Lente Estándar $deg° (${minZoomRatio.toStringAsFixed(1)}x)'
        : 'Lente Estándar ~$deg° (sin verificar)';
  }

  /// Resolves the widest rear camera from Android Camera2 / iOS capability
  /// snapshots (`VrSpatialTrackingPlugin.availability()['cameraDevices']`).
  factory VrCameraFovProfile.fromCameraDevices(List<dynamic>? devices) {
    if (devices == null || devices.isEmpty) return unverifiedStandard;

    double bestFov = -1.0;
    double bestMinZoom = 1.0;
    double bestMaxZoom = 1.0;
    bool bestUltraWide = false;
    String? bestId;

    for (final raw in devices) {
      if (raw is! Map) continue;
      final facing = raw['lensFacing']?.toString();
      if (facing != 'back') continue;

      final minZ = (raw['minZoomRatio'] as num?)?.toDouble() ?? 1.0;
      final maxZ = (raw['maxZoomRatio'] as num?)?.toDouble() ?? 1.0;
      var fov = (raw['estimatedHorizontalFovDeg'] as num?)?.toDouble() ?? 72.0;
      // Logical multi-cameras with minZoom < 0.85 expose an effective ultra-wide
      // FOV scaled inversely by minZoomRatio when zoomed out to 0.5x–0.6x.
      if (minZ > 0.25 && minZ < 0.85 && fov < 95.0) {
        final scaled = (2.0 *
                math.atan(math.tan((fov * math.pi / 180.0) * 0.5) / minZ) *
                180.0 /
                math.pi)
            .clamp(fov, 132.0);
        fov = scaled;
      }
      final isUltraWide =
          raw['isUltraWideOrFisheye'] == true || fov >= 95.0 || minZ < 0.85;
      if (fov > bestFov) {
        bestFov = fov;
        bestMinZoom = minZ;
        bestMaxZoom = maxZ;
        bestUltraWide = isUltraWide;
        bestId = raw['id']?.toString();
      }
    }

    if (bestFov <= 0) return unverifiedStandard;
    final clampedH = bestFov.clamp(45.0, 145.0);
    // Approximate 4:3 vertical FOV from horizontal FOV.
    final vRad = 2.0 * math.atan(math.tan(clampedH * math.pi / 360.0) * 0.75);
    return VrCameraFovProfile(
      horizontalFovDeg: clampedH,
      verticalFovDeg: (vRad * 180.0 / math.pi).clamp(32.0, 120.0),
      minZoomRatio: bestMinZoom,
      maxZoomRatio: bestMaxZoom,
      hasUltraWideFisheye: bestUltraWide,
      verifiedFromHardware: true,
      cameraId: bestId,
    );
  }

  /// Projects a normalized camera image coordinate `(u, v) in [0..1]` at
  /// estimated forward depth [depthMeters] into head-relative metric space
  /// (`+X` right, `+Y` up, `-Z` forward).
  vm.Vector3 projectUvToHeadRelativeMeters(
    double u,
    double v, {
    required double depthMeters,
    double verticalBiasMeters = -0.06,
  }) {
    final z = depthMeters.clamp(0.24, 1.45);
    final halfW = z * math.tan((horizontalFovDeg * math.pi / 180.0) * 0.5);
    final halfH = z * math.tan((verticalFovDeg * math.pi / 180.0) * 0.5);
    final nx = ((u - 0.5) * 2.0).clamp(-1.0, 1.0);
    final ny = ((0.5 - v) * 2.0).clamp(-1.0, 1.0);
    return vm.Vector3(
      (nx * halfW).clamp(-0.68, 0.68),
      (ny * halfH + verticalBiasMeters).clamp(-0.48, 0.45),
      -z,
    );
  }
}

enum VrHandCameraPair {
  visorJoystick('Visor–mando'),
  visorFaro('Visor–Faro'),
  joystickFaro('Mando–Faro');

  const VrHandCameraPair(this.label);
  final String label;
}

/// Error between two observed positions of the same hand in visor space.
typedef VrHandCameraAgreement = ({
  ControllerHand hand,
  VrHandCameraPair pair,
  double meters,
  int percent,
});

/// Real-time comparison of visor, controller and Faro hand observations.
final class VrDualDeviceHandComparison {
  const VrDualDeviceHandComparison({
    required this.visorProfile,
    required this.visorSeesLeft,
    required this.visorSeesRight,
    required this.joystickSeesHand,
    this.joystickSeesLeft = false,
    this.pcSeesLeft = false,
    this.pcSeesRight = false,
    this.activeCameraCount = 0,
    required this.joystickCameraRole,
    this.visorLeftMeters,
    this.joystickLeftMeters,
    this.pcLeftMeters,
    this.agreements = const [],
    required this.visorRightMeters,
    required this.joystickRightMeters,
    this.pcRightMeters,
    required this.fusedLeftMeters,
    required this.fusedRightMeters,
    required this.agreementMeters,
    required this.agreementPercent,
    required this.activeFusionMode,
    required this.summaryBadge,
    required this.timestampMicros,
    this.fusedLeftPosture = VrHandPosture.unknown,
    this.fusedRightPosture = VrHandPosture.unknown,
    this.joystickLeftPosture = VrHandPosture.unknown,
    this.joystickRightPosture = VrHandPosture.unknown,
  });

  final VrCameraFovProfile visorProfile;
  final bool visorSeesLeft;
  final bool visorSeesRight;
  final bool joystickSeesHand;
  final bool joystickSeesLeft;
  final bool pcSeesLeft;
  final bool pcSeesRight;
  final int activeCameraCount;
  final String joystickCameraRole;
  final vm.Vector3? visorLeftMeters;
  final vm.Vector3? joystickLeftMeters;
  final vm.Vector3? pcLeftMeters;
  final vm.Vector3? visorRightMeters;
  final vm.Vector3? joystickRightMeters;
  final vm.Vector3? pcRightMeters;
  final vm.Vector3? fusedLeftMeters;
  final vm.Vector3? fusedRightMeters;
  /// All comparable fresh pairs, including outliers rejected by fusion.
  final List<VrHandCameraAgreement> agreements;

  /// Maximum error across measured pairs. Null when no pair was comparable.
  final double? agreementMeters;
  final int? agreementPercent;
  final String activeFusionMode;
  final String summaryBadge;
  final int timestampMicros;
  final VrHandPosture fusedLeftPosture;
  final VrHandPosture fusedRightPosture;
  final VrHandPosture joystickLeftPosture;
  final VrHandPosture joystickRightPosture;

  bool get pcSeesAnyHand => pcSeesLeft || pcSeesRight;
}

const _visor = 1, _joystick = 2, _faro = 4;
const _maxCameraSkewUs = 120000;

/// Advance the filter on observations, never on a read by the HUD or either
/// eye. An unrelated wrist, a vote expiring or a different clock cannot
/// repeatedly smooth the same position.
class _WristHistory {
  final _filter = OneEuroFilter(minCutoff: 3.4, beta: 0.18);
  (int, int, int)? _sources;
  vm.Vector3? _position;
  int _lastUs = -1;
  int pressedBy = 0;

  vm.Vector3 smooth(vm.Vector3 raw, int visorUs, int joyUs, int faroUs,
      {required bool prefiltered}) {
    final sources = (visorUs, joyUs, faroUs);
    if (sources == _sources) return _position!;
    final stamp = math.max(visorUs, math.max(joyUs, faroUs));
    if (prefiltered || stamp <= _lastUs || stamp - _lastUs > 250000) {
      _filter.reset();
    }
    _sources = sources;
    _lastUs = stamp;
    return _position = prefiltered ? raw :
        _filter.filter(raw, DateTime.fromMicrosecondsSinceEpoch(stamp));
  }

  void reset() {
    _filter.reset();
    _sources = null;
    _position = null;
    _lastUs = -1;
    pressedBy = 0;
  }
}

/// Real-time dual-device (Visor Fisheye/Standard + 2D Joystick phone camera)
/// hand position comparator & smoother producing dual-hand (`left` & `right`)
/// `VrTrackedHandsSnapshot` for both virtual worlds and passthrough Mixed Reality.
class VrDualDeviceHandFusionEngine {
  VrDualDeviceHandFusionEngine({
    this.freshnessMicros = 750000,
    VrCameraFovProfile? initialVisorProfile,
  }) : _visorProfile =
           initialVisorProfile ?? VrCameraFovProfile.unverifiedStandard;

  final int freshnessMicros;
  VrCameraFovProfile _visorProfile;

  final _leftHistory = _WristHistory();
  final _rightHistory = _WristHistory();
  VrTrackedHandsSnapshot? _cached;
  int _cachedMask = -1;
  double _cachedPinch = 0;
  int _lastAlignedJoystickUs = -1;
  vm.Vector3? _pcLeftVelocity, _pcRightVelocity;
  bool _leftTipFromVisor = false, _rightTipFromVisor = false;

  final OneEuroFilter _leftPinchTipFilter = OneEuroFilter(
    minCutoff: 3.8,
    beta: 0.22,
  );
  final OneEuroFilter _rightPinchTipFilter = OneEuroFilter(
    minCutoff: 3.8,
    beta: 0.22,
  );
  final VrHandKinematicSolver kinematicSolver = VrHandKinematicSolver();
  bool _visorLeftTipLocalized = false, _visorRightTipLocalized = false;
  bool _visorLeftInfilled = false;
  bool _visorRightInfilled = false;
  vm.Vector3? _lastHeadPos;
  vm.Quaternion? _lastHeadOrientation;

  vm.Vector3? _visorLeftRaw;
  vm.Vector3? _visorRightRaw;
  vm.Vector3? _visorLeftPinchTipRaw;
  vm.Vector3? _visorRightPinchTipRaw;
  double _visorLeftDepthMeters = 0.52;
  double _visorRightDepthMeters = 0.52;
  bool _hasLeftDepth = false;
  bool _hasRightDepth = false;
  double _visorLeftConf = 0.0;
  double _visorRightConf = 0.0;
  double _visorLeftPinch = 0.0;
  double _visorRightPinch = 0.0;
  VrPinchFinger? _visorLeftActiveFinger;
  VrPinchFinger? _visorRightActiveFinger;
  Map<VrPinchFinger, double> _visorLeftFingerStrengths =
      const <VrPinchFinger, double>{};
  Map<VrPinchFinger, double> _visorRightFingerStrengths =
      const <VrPinchFinger, double>{};
  List<vm.Vector3>? _visorLeftLandmarks21;
  List<vm.Vector3>? _visorRightLandmarks21;
  List<vm.Vector3>? _visorLeftWorldLandmarks21;
  List<vm.Vector3>? _visorRightWorldLandmarks21;
  VrHandPosture _visorLeftPosture = VrHandPosture.unknown;
  VrHandPosture _visorRightPosture = VrHandPosture.unknown;
  double _visorLeftOpenness = 0.5;
  double _visorRightOpenness = 0.5;
  int _lastMediaPipeHandsUs = -1;
  int _lastVisorUs = -1;
  int _visorLeftCaptureUs = -1;
  int _visorRightCaptureUs = -1;

  vm.Vector3? _joystickHandRaw;
  double _joystickHandConf = 0.0;
  double _joystickRightPinch = 0.0;
  VrPinchFinger? _joystickRightActiveFinger;
  VrHandPosture _joystickRightPosture = VrHandPosture.unknown;
  double _joystickRightOpenness = 0.5;
  vm.Vector3? _joystickLeftRaw;
  double _joystickLeftConf = 0.0;
  double _joystickLeftPinch = 0.0;
  VrPinchFinger? _joystickLeftActiveFinger;
  VrHandPosture _joystickLeftPosture = VrHandPosture.unknown;
  double _joystickLeftOpenness = 0.5;
  bool _joystickUsesMediaPipe21 = false;
  String _joystickRole = 'front_upper';
  int _lastJoystickUs = -1;
  final vm.Vector3 _joystickToVisorOffset = vm.Vector3.zero();
  bool _hasJoystickAlignment = false;

  vm.Vector3? _pcLeftRaw;
  vm.Vector3? _pcRightRaw;
  double _pcLeftConf = 0.0;
  double _pcRightConf = 0.0;
  bool _pcLeftRaised = false;
  bool _pcRightRaised = false;
  bool? _pcLeftIndexExtended;
  bool? _pcRightIndexExtended;
  double _pcLeftPinch = 0.0;
  double _pcRightPinch = 0.0;
  VrPinchFinger? _pcLeftActiveFinger;
  VrPinchFinger? _pcRightActiveFinger;
  Map<VrPinchFinger, double> _pcLeftFingerStrengths =
      const <VrPinchFinger, double>{};
  Map<VrPinchFinger, double> _pcRightFingerStrengths =
      const <VrPinchFinger, double>{};
  VrCompactMudraSample? _joystickLeftMudra;
  VrCompactMudraSample? _joystickRightMudra;
  VrCompactMudraSample? _pcLeftMudra;
  VrCompactMudraSample? _pcRightMudra;
  int _lastPcUs = -1;
  int _pcLeftCaptureUs = -1;
  int _pcRightCaptureUs = -1;

  VrDualDeviceHandComparison? _latestComparison;

  VrCameraFovProfile get visorProfile => _visorProfile;
  VrDualDeviceHandComparison? get latestComparison => _latestComparison;

  void updateVisorCameraProfile(VrCameraFovProfile profile) {
    _cachedMask = -1;
    _visorProfile = profile;
  }

  void updateVisorCameraDevices(List<dynamic>? devices) {
    updateVisorCameraProfile(VrCameraFovProfile.fromCameraDevices(devices));
  }

  /// Estimates real metric distance (`Z`, meters) from the Visor camera to a
  /// tracked 21-point hand using anatomical palm span (`wrist(0) <-> middleMCP(9)`
  /// ≈ `0.088 m`) and the verified camera horizontal FOV, fused with per-hand
  /// ARCore 16-bit depth (when available) or room depth grid at the palm UV.
  double _estimatePalmDepthMeters(
    VrHandLandmarks21 hand,
    double? measuredDepthMeters, {
    VrRoomDepthGrid? depthGrid,
  }) {
    final wrist = hand.landmarks[0];
    final middleMcp = hand.landmarks[9];
    final dx = middleMcp.x - wrist.x;
    final dy = middleMcp.y - wrist.y;
    final palmNorm = math.sqrt(dx * dx + dy * dy).clamp(0.045, 0.65);
    final hfovRad = (_visorProfile.horizontalFovDeg * math.pi / 180.0).clamp(
      0.60,
      2.50,
    );
    final fNorm = 0.5 / math.tan(hfovRad * 0.5);
    final palmEst = (0.088 * fNorm / palmNorm).clamp(0.24, 1.35);

    // Priority 1: Per-hand 3x3 median ARCore 16-bit depth sampled directly at
    // this hand's palm pixels in the exact same camera frame.
    final directArDepth = hand.measuredPalmDepthMeters;
    if (directArDepth != null &&
        directArDepth.isFinite &&
        directArDepth >= 0.20 &&
        directArDepth <= 1.35) {
      // Reject obvious background bleed (> 45 cm farther than optical palm span).
      if (directArDepth <= palmEst + 0.45) {
        return (directArDepth * 0.80 + palmEst * 0.20).clamp(0.22, 1.35);
      }
    }

    // Priority 2: Bilinear ARCore depth grid sampled at the palm's UV center,
    // gated to arm-reach consistency against optical palm span.
    if (depthGrid != null) {
      final uv = hand.palmCenterUv;
      final gridDepth = depthGrid.sampleNormalized(uv.x, uv.y);
      if (gridDepth != null &&
          gridDepth.isFinite &&
          gridDepth >= 0.22 &&
          gridDepth <= 1.15 &&
          (gridDepth - palmEst).abs() <= 0.30) {
        return (gridDepth * 0.72 + palmEst * 0.28).clamp(0.22, 1.35);
      }
    }

    // Priority 3: Legacy center depth measurement (only if close to palm scale).
    if (measuredDepthMeters != null &&
        measuredDepthMeters.isFinite &&
        measuredDepthMeters >= 0.25 &&
        measuredDepthMeters <= 1.35 &&
        (measuredDepthMeters - palmEst).abs() <= 0.35) {
      return (measuredDepthMeters * 0.55 + palmEst * 0.45).clamp(0.24, 1.35);
    }
    return palmEst;
  }

  // A normalized wrist span alone only estimates depth. Allow direct touch
  // with an in-frame tip and either a valid optical depth sample at the
  // pinch or a metric index segment usable by VrHandLaserAim.
  static bool _tipLocalized(VrHandLandmarks21 hand, double palmDepth) {
    if (!hand.confidence.isFinite || hand.confidence < .30) return false;
    bool visible(vm.Vector3 p) =>
        p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1;
    if (!visible(hand.landmarks[4]) || !visible(hand.landmarks[8])) return false;
    final depth = hand.measuredPinchDepthMeters;
    if (depth != null && depth >= .20 && depth <= 1.45 &&
        (depth - palmDepth).abs() <= .22) {
      return true;
    }
    final world = hand.worldLandmarks;
    if (world == null) return false;
    final finger = world[8].distanceToSquared(world[5]);
    return finger > .015 * .015 && finger.isFinite &&
        world[8].distanceToSquared(world[4]) < .24 * .24;
  }

  /// Project the winning non-index contact from this wrist's already
  /// stabilized joints. The index midpoint and its ARCore depth remain
  /// independent for laser aim, direct touch and Air Paint.
  vm.Vector3? _primaryPinchTip(
    VrPinchFinger? finger,
    Map<VrPinchFinger, double> localStrengths,
    List<vm.Vector3>? points,
    List<vm.Vector3>? world,
    double palmDepth,
  ) {
    // A remote-only vote cannot turn an unrelated local tip into a contact.
    if (finger == null ||
        finger == VrPinchFinger.indexFinger ||
        points == null ||
        (localStrengths[finger] ?? 0) < VrPinchTapAndTypeDetector.indexClickOpen) {
      return null;
    }
    final i = finger.tipLandmarkIndex;
    final thumb = points[4], tip = points[i];
    bool onScreen(vm.Vector3 p) =>
        p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1;
    if (!onScreen(thumb) || !onScreen(tip)) return null;
    var depth = palmDepth;
    if (world != null) {
      // Metric z is positive away from the camera. Use the same landmark
      // center as palmCenterUv, independent of the model's world origin.
      final palmZ = (world[0].z + world[5].z + world[9].z + world[17].z) * .25;
      final dz = (world[4].z + world[i].z) * .5 - palmZ;
      if (dz.isFinite && dz.abs() <= .22) depth += dz;
    }
    return _visorProfile.projectUvToHeadRelativeMeters(
      (thumb.x + tip.x) * .5,
      (thumb.y + tip.y) * .5,
      depthMeters: depth,
    );
  }

  /// Records native 21-point MediaPipe `HandLandmarker` hands from the Visor
  /// camera, stabilizing 21-joint skeletons via [VrHandKinematicSolver]
  /// (Monado-Mercury anatomical bone lengths + One-Euro + HaWoR world-space
  /// head-motion decoupling & FOV-edge infiller), fused with ARCore depth.
  void updateVisorLandmarkedHands({
    required int timestampMicros,
    required List<VrHandLandmarks21> hands,
    double? measuredDepthMeters,
    VrRoomDepthGrid? depthGrid,
    vm.Vector3? headPosition,
    vm.Quaternion? headOrientation,
  }) {
    _cachedMask = -1;
    _lastVisorUs = timestampMicros;
    _lastMediaPipeHandsUs = timestampMicros;
    if (headPosition != null && headOrientation != null) {
      _lastHeadPos = headPosition.clone();
      _lastHeadOrientation = headOrientation.clone();
    }

    VrHandLandmarks21? left;
    VrHandLandmarks21? right;
    for (final h in hands) {
      if (h.hand == ControllerHand.left) {
        if (left == null || h.confidence > left.confidence) left = h;
      } else {
        if (right == null || h.confidence > right.confidence) right = h;
      }
    }

    if (left != null) {
      _visorLeftCaptureUs = timestampMicros;
      final rawDepth = _estimatePalmDepthMeters(
        left,
        measuredDepthMeters,
        depthGrid: depthGrid,
      );
      _visorLeftDepthMeters = _hasLeftDepth
          ? (_visorLeftDepthMeters * 0.55 + rawDepth * 0.45)
          : rawDepth;
      _hasLeftDepth = true;
      final pinchDepth =
          (left.measuredPinchDepthMeters != null &&
              (left.measuredPinchDepthMeters! - _visorLeftDepthMeters).abs() <=
                  0.22)
          ? (left.measuredPinchDepthMeters! * 0.70 +
                _visorLeftDepthMeters * 0.30)
          : _visorLeftDepthMeters;
      final uv = left.palmCenterUv;
      final rawHeadRel = _visorProfile.projectUvToHeadRelativeMeters(
        uv.x,
        uv.y,
        depthMeters: _visorLeftDepthMeters,
      );
      final thumbTip = left.landmarks[4];
      final indexTip = left.landmarks[8];
      final rawPinchHeadRel = _visorProfile.projectUvToHeadRelativeMeters(
        (thumbTip.x + indexTip.x) * 0.5,
        (thumbTip.y + indexTip.y) * 0.5,
        depthMeters: pinchDepth,
      );
      final stabilized = kinematicSolver.stabilizeObserved(
        hand: ControllerHand.left,
        timestampMicros: timestampMicros,
        rawLandmarks21Normalized: left.landmarks,
        rawWorldLandmarks21: left.worldLandmarks,
        rawHeadRelativeMeters: rawHeadRel,
        rawPinchTipHeadRelativeMeters: rawPinchHeadRel,
        confidence: left.confidence.clamp(0.35, 1.0),
        headPosition: headPosition ?? _lastHeadPos,
        headOrientation: headOrientation ?? _lastHeadOrientation,
      );
      final cleanLeft = VrHandLandmarks21(
        hand: ControllerHand.left,
        landmarks: stabilized.landmarks21Normalized,
        worldLandmarks: stabilized.worldLandmarks21,
        confidence: stabilized.confidence,
        timestampMicros: timestampMicros,
        measuredPalmDepthMeters: left.measuredPalmDepthMeters,
        measuredPinchDepthMeters: left.measuredPinchDepthMeters,
      );
      _visorLeftRaw = stabilized.headRelativeMeters;
      _visorLeftPinchTipRaw = stabilized.pinchTipHeadRelativeMeters;
      _visorLeftTipLocalized = _tipLocalized(left, _visorLeftDepthMeters);
      _visorLeftInfilled = false;
      _visorLeftConf = cleanLeft.confidence.clamp(0.35, 1.0);
      _visorLeftFingerStrengths = cleanLeft.allPinchStrengths;
      _visorLeftActiveFinger = cleanLeft.dominantPinchFinger;
      _visorLeftPinch = cleanLeft.maxPinchStrength;
      _visorLeftLandmarks21 = cleanLeft.landmarks;
      _visorLeftWorldLandmarks21 = cleanLeft.worldLandmarks;
      final leftGesture = cleanLeft.classifyPosture();
      _visorLeftPosture = leftGesture.posture;
      _visorLeftOpenness = leftGesture.openness;
    } else {
      final infilled = kinematicSolver.infillIfDropout(
        hand: ControllerHand.left,
        nowMicros: timestampMicros,
        headPosition: headPosition ?? _lastHeadPos,
        headOrientation: headOrientation ?? _lastHeadOrientation,
      );
      if (infilled != null) {
        _visorLeftRaw = infilled.headRelativeMeters;
        _visorLeftPinchTipRaw = infilled.pinchTipHeadRelativeMeters;
        _visorLeftInfilled = true;
        _visorLeftConf = infilled.confidence;
        // Smoothly decay pinch strength during brief dropout infill so a lost
        // hand never stays stuck at 100 % pinch.
        _visorLeftPinch *= 0.65;
        if (_visorLeftFingerStrengths.isNotEmpty) {
          _visorLeftFingerStrengths = <VrPinchFinger, double>{
            for (final e in _visorLeftFingerStrengths.entries)
              e.key: (e.value * 0.65).clamp(0.0, 1.0),
          };
        }
        _visorLeftLandmarks21 = infilled.landmarks21Normalized;
        _visorLeftWorldLandmarks21 = infilled.worldLandmarks21;
      } else {
        _visorLeftRaw = null;
        _visorLeftPinchTipRaw = null;
        _visorLeftInfilled = false;
        _hasLeftDepth = false;
        _visorLeftConf = 0.0;
        _visorLeftPinch = 0.0;
        _visorLeftActiveFinger = null;
        _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
        _visorLeftLandmarks21 = null;
        _visorLeftWorldLandmarks21 = null;
        _visorLeftPosture = VrHandPosture.unknown;
        _visorLeftOpenness = 0.5;
      }
    }

    if (right != null) {
      _visorRightCaptureUs = timestampMicros;
      final rawDepth = _estimatePalmDepthMeters(
        right,
        measuredDepthMeters,
        depthGrid: depthGrid,
      );
      _visorRightDepthMeters = _hasRightDepth
          ? (_visorRightDepthMeters * 0.55 + rawDepth * 0.45)
          : rawDepth;
      _hasRightDepth = true;
      final pinchDepth =
          (right.measuredPinchDepthMeters != null &&
              (right.measuredPinchDepthMeters! - _visorRightDepthMeters)
                      .abs() <=
                  0.22)
          ? (right.measuredPinchDepthMeters! * 0.70 +
                _visorRightDepthMeters * 0.30)
          : _visorRightDepthMeters;
      final uv = right.palmCenterUv;
      final rawHeadRel = _visorProfile.projectUvToHeadRelativeMeters(
        uv.x,
        uv.y,
        depthMeters: _visorRightDepthMeters,
      );
      final thumbTip = right.landmarks[4];
      final indexTip = right.landmarks[8];
      final rawPinchHeadRel = _visorProfile.projectUvToHeadRelativeMeters(
        (thumbTip.x + indexTip.x) * 0.5,
        (thumbTip.y + indexTip.y) * 0.5,
        depthMeters: pinchDepth,
      );
      final stabilized = kinematicSolver.stabilizeObserved(
        hand: ControllerHand.right,
        timestampMicros: timestampMicros,
        rawLandmarks21Normalized: right.landmarks,
        rawWorldLandmarks21: right.worldLandmarks,
        rawHeadRelativeMeters: rawHeadRel,
        rawPinchTipHeadRelativeMeters: rawPinchHeadRel,
        confidence: right.confidence.clamp(0.35, 1.0),
        headPosition: headPosition ?? _lastHeadPos,
        headOrientation: headOrientation ?? _lastHeadOrientation,
      );
      final cleanRight = VrHandLandmarks21(
        hand: ControllerHand.right,
        landmarks: stabilized.landmarks21Normalized,
        worldLandmarks: stabilized.worldLandmarks21,
        confidence: stabilized.confidence,
        timestampMicros: timestampMicros,
        measuredPalmDepthMeters: right.measuredPalmDepthMeters,
        measuredPinchDepthMeters: right.measuredPinchDepthMeters,
      );
      _visorRightRaw = stabilized.headRelativeMeters;
      _visorRightPinchTipRaw = stabilized.pinchTipHeadRelativeMeters;
      _visorRightTipLocalized = _tipLocalized(right, _visorRightDepthMeters);
      _visorRightInfilled = false;
      _visorRightConf = cleanRight.confidence.clamp(0.35, 1.0);
      _visorRightFingerStrengths = cleanRight.allPinchStrengths;
      _visorRightActiveFinger = cleanRight.dominantPinchFinger;
      _visorRightPinch = cleanRight.maxPinchStrength;
      _visorRightLandmarks21 = cleanRight.landmarks;
      _visorRightWorldLandmarks21 = cleanRight.worldLandmarks;
      final rightGesture = cleanRight.classifyPosture();
      _visorRightPosture = rightGesture.posture;
      _visorRightOpenness = rightGesture.openness;
    } else {
      final infilled = kinematicSolver.infillIfDropout(
        hand: ControllerHand.right,
        nowMicros: timestampMicros,
        headPosition: headPosition ?? _lastHeadPos,
        headOrientation: headOrientation ?? _lastHeadOrientation,
      );
      if (infilled != null) {
        _visorRightRaw = infilled.headRelativeMeters;
        _visorRightPinchTipRaw = infilled.pinchTipHeadRelativeMeters;
        _visorRightInfilled = true;
        _visorRightConf = infilled.confidence;
        _visorRightPinch *= 0.65;
        if (_visorRightFingerStrengths.isNotEmpty) {
          _visorRightFingerStrengths = <VrPinchFinger, double>{
            for (final e in _visorRightFingerStrengths.entries)
              e.key: (e.value * 0.65).clamp(0.0, 1.0),
          };
        }
        _visorRightLandmarks21 = infilled.landmarks21Normalized;
        _visorRightWorldLandmarks21 = infilled.worldLandmarks21;
      } else {
        _visorRightRaw = null;
        _visorRightPinchTipRaw = null;
        _visorRightInfilled = false;
        _hasRightDepth = false;
        _visorRightConf = 0.0;
        _visorRightPinch = 0.0;
        _visorRightActiveFinger = null;
        _visorRightFingerStrengths = const <VrPinchFinger, double>{};
        _visorRightLandmarks21 = null;
        _visorRightWorldLandmarks21 = null;
        _visorRightPosture = VrHandPosture.unknown;
        _visorRightOpenness = 0.5;
      }
    }
  }

  /// True when either visor hand is currently bridged by the short FOV-edge
  /// kinematic motion infiller.
  bool get hasInfilledHand => _visorLeftInfilled || _visorRightInfilled;

  /// Records a dual-hand observation extracted from the Visor camera frame,
  /// projected accurately using the verified [visorProfile] FOV (Fisheye `~120°`
  /// or Standard `~72°`) and optional ARCore depth [measuredDepthMeters].
  void updateVisorObservation({
    required int timestampMicros,
    vm.Vector2? leftUv,
    double leftConfidence = 0.0,
    double leftPinchStrength = 0.0,
    vm.Vector2? rightUv,
    double rightConfidence = 0.0,
    double rightPinchStrength = 0.0,
    double? measuredDepthMeters,
  }) {
    // Do not downgrade fresh 21-point MediaPipe landmarks with coarse skin blobs.
    if (_lastMediaPipeHandsUs >= 0 &&
        timestampMicros - _lastMediaPipeHandsUs <= 600000) {
      return;
    }
    final depth = (measuredDepthMeters != null &&
            measuredDepthMeters.isFinite &&
            measuredDepthMeters >= 0.25 &&
            measuredDepthMeters <= 1.35)
        ? measuredDepthMeters
        : (_visorProfile.hasUltraWideFisheye ? 0.50 : 0.58);

    _cachedMask = -1;
    _lastVisorUs = timestampMicros;
    _visorLeftInfilled = false;
    _visorLeftPinchTipRaw = null;
    _visorLeftPosture = VrHandPosture.unknown;
    _visorLeftOpenness = 0.5;
    if (leftUv != null && leftConfidence >= 0.25) {
      _visorLeftCaptureUs = timestampMicros;
      _visorLeftRaw = _visorProfile.projectUvToHeadRelativeMeters(
        leftUv.x,
        leftUv.y,
        depthMeters: depth,
      );
      _visorLeftConf = leftConfidence.clamp(0.0, 1.0);
      _visorLeftPinch = leftPinchStrength.clamp(0.0, 1.0);
      _visorLeftActiveFinger = null;
      _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
      _visorLeftLandmarks21 = null;
      _visorLeftWorldLandmarks21 = null;
    } else {
      _visorLeftRaw = null;
      _visorLeftConf = 0.0;
      _visorLeftPinch = 0.0;
      _visorLeftActiveFinger = null;
      _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
      _visorLeftLandmarks21 = null;
      _visorLeftWorldLandmarks21 = null;
    }

    _visorRightInfilled = false;
    _visorRightPinchTipRaw = null;
    _visorRightPosture = VrHandPosture.unknown;
    _visorRightOpenness = 0.5;
    if (rightUv != null && rightConfidence >= 0.25) {
      _visorRightCaptureUs = timestampMicros;
      _visorRightRaw = _visorProfile.projectUvToHeadRelativeMeters(
        rightUv.x,
        rightUv.y,
        depthMeters: depth,
      );
      _visorRightConf = rightConfidence.clamp(0.0, 1.0);
      _visorRightPinch = rightPinchStrength.clamp(0.0, 1.0);
      _visorRightActiveFinger = null;
      _visorRightFingerStrengths = const <VrPinchFinger, double>{};
      _visorRightLandmarks21 = null;
      _visorRightWorldLandmarks21 = null;
    } else {
      _visorRightRaw = null;
      _visorRightConf = 0.0;
      _visorRightPinch = 0.0;
      _visorRightActiveFinger = null;
      _visorRightFingerStrengths = const <VrPinchFinger, double>{};
      _visorRightLandmarks21 = null;
      _visorRightWorldLandmarks21 = null;
    }
  }

  static VrPinchFinger? _parsePinchFingerName(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    for (final f in VrPinchFinger.values) {
      if (f.name == raw || f.name.toLowerCase() == raw.toLowerCase()) return f;
    }
    return switch (raw.toLowerCase()) {
      'index' => VrPinchFinger.indexFinger,
      'middle' => VrPinchFinger.middleFinger,
      'ring' => VrPinchFinger.ringFinger,
      'pinky' => VrPinchFinger.pinkyFinger,
      _ => null,
    };
  }

  vm.Vector3 _projectJoystickUv(vm.Vector2 uv, double depth) {
    // Upward joystick camera sits ~30 cm below eye level looking slightly up.
    return vm.Vector3(
      ((uv.x - 0.5) * 0.56).clamp(-0.62, 0.62),
      ((0.5 - uv.y) * 0.42 - 0.14).clamp(-0.46, 0.36),
      -depth.clamp(0.24, 1.35),
    );
  }

  /// Records a live observation received from the paired 2D Joystick phone's
  /// camera (`C2` rear / `C3` front upward) so we can compare and fuse in real
  /// time against what the Visor lens and Desktop Faro see.
  void updateJoystickObservation({
    required int timestampMicros,
    vm.Vector2? handUv,
    double confidence = 0.0,
    String cameraRole = 'front_upper',
    double? acousticRangeMeters,
  }) {
    _cachedMask = -1;
    _lastJoystickUs = timestampMicros;
    _joystickRole = cameraRole;
    _joystickUsesMediaPipe21 = false;
    _joystickLeftMudra = null;
    _joystickRightMudra = null;
    _joystickLeftPosture = VrHandPosture.unknown;
    _joystickRightPosture = VrHandPosture.unknown;
    _joystickLeftOpenness = 0.5;
    _joystickRightOpenness = 0.5;
    _joystickLeftRaw = null;
    _joystickLeftConf = 0.0;
    _joystickLeftPinch = 0.0;
    _joystickLeftActiveFinger = null;
    _joystickRightPinch = 0.0;
    _joystickRightActiveFinger = null;
    if (handUv != null && confidence >= 0.20) {
      final depth = (acousticRangeMeters != null &&
              acousticRangeMeters.isFinite &&
              acousticRangeMeters >= 0.25 &&
              acousticRangeMeters <= 1.35)
          ? acousticRangeMeters
          : 0.60;
      _joystickHandRaw = _projectJoystickUv(handUv, depth);
      _joystickHandConf = confidence.clamp(0.0, 1.0);
    } else {
      _joystickHandRaw = null;
      _joystickHandConf = 0.0;
    }
  }

  /// Records native 21-point MediaPipe left+right hand + 4-finger Pinch
  /// observations streamed from the paired Joystick smartphone camera (`C3`/`C2`).
  void updateJoystickLandmarkedHands({
    required int timestampMicros,
    String cameraRole = 'front_upper',
    vm.Vector2? rightUv,
    double rightConfidence = 0.0,
    double? rightDepthMeters,
    double rightPinchStrength = 0.0,
    String? rightPinchFinger,
    String? rightGesture,
    double? rightOpenness,
    String? rightMudraWire,
    vm.Vector2? leftUv,
    double leftConfidence = 0.0,
    double? leftDepthMeters,
    double leftPinchStrength = 0.0,
    String? leftPinchFinger,
    String? leftGesture,
    double? leftOpenness,
    String? leftMudraWire,
    double? acousticRangeMeters,
  }) {
    _cachedMask = -1;
    _lastJoystickUs = timestampMicros;
    _joystickRole = cameraRole;
    _joystickUsesMediaPipe21 = true;

    double resolveDepth(double? palmDepth) {
      if (palmDepth != null &&
          palmDepth.isFinite &&
          palmDepth >= 0.24 &&
          palmDepth <= 1.35) {
        return palmDepth;
      }
      if (acousticRangeMeters != null &&
          acousticRangeMeters.isFinite &&
          acousticRangeMeters >= 0.25 &&
          acousticRangeMeters <= 1.35) {
        return acousticRangeMeters;
      }
      return 0.56;
    }

    if (rightUv != null && rightConfidence >= 0.25) {
      _joystickHandRaw = _projectJoystickUv(
        rightUv,
        resolveDepth(rightDepthMeters),
      );
      _joystickHandConf = rightConfidence.clamp(0.0, 1.0);
      _joystickRightPinch = rightPinchStrength.clamp(0.0, 1.0);
      _joystickRightActiveFinger = _parsePinchFingerName(rightPinchFinger);
      _joystickRightPosture = VrHandPosture.tryParse(rightGesture);
      _joystickRightOpenness =
          (rightOpenness != null && rightOpenness.isFinite)
              ? rightOpenness.clamp(0.0, 1.0)
              : 0.5;
      _joystickRightMudra =
          VrCompactMudraSample.tryParseWire(
            rightMudraWire,
            roleOverride: VrVMudraCameraRole.joystickUpward,
          ) ??
          VrCompactMudraSample.fromCoarsePose(
            hand: ControllerHand.right,
            cameraRole: VrVMudraCameraRole.joystickUpward,
            confidence: _joystickHandConf,
            posture: _joystickRightPosture,
            openness: _joystickRightOpenness,
            isPinching: _joystickRightPinch >= 0.68,
            palmX: rightUv.x,
            palmY: rightUv.y,
            palmDepthMeters: resolveDepth(rightDepthMeters),
          );
    } else {
      _joystickHandRaw = null;
      _joystickHandConf = 0.0;
      _joystickRightPinch = 0.0;
      _joystickRightActiveFinger = null;
      _joystickRightPosture = VrHandPosture.unknown;
      _joystickRightOpenness = 0.5;
      _joystickRightMudra = null;
    }

    if (leftUv != null && leftConfidence >= 0.25) {
      _joystickLeftRaw = _projectJoystickUv(
        leftUv,
        resolveDepth(leftDepthMeters),
      );
      _joystickLeftConf = leftConfidence.clamp(0.0, 1.0);
      _joystickLeftPinch = leftPinchStrength.clamp(0.0, 1.0);
      _joystickLeftActiveFinger = _parsePinchFingerName(leftPinchFinger);
      _joystickLeftPosture = VrHandPosture.tryParse(leftGesture);
      _joystickLeftOpenness =
          (leftOpenness != null && leftOpenness.isFinite)
              ? leftOpenness.clamp(0.0, 1.0)
              : 0.5;
      _joystickLeftMudra =
          VrCompactMudraSample.tryParseWire(
            leftMudraWire,
            roleOverride: VrVMudraCameraRole.joystickUpward,
          ) ??
          VrCompactMudraSample.fromCoarsePose(
            hand: ControllerHand.left,
            cameraRole: VrVMudraCameraRole.joystickUpward,
            confidence: _joystickLeftConf,
            posture: _joystickLeftPosture,
            openness: _joystickLeftOpenness,
            isPinching: _joystickLeftPinch >= 0.68,
            palmX: leftUv.x,
            palmY: leftUv.y,
            palmDepthMeters: resolveDepth(leftDepthMeters),
          );
    } else {
      _joystickLeftRaw = null;
      _joystickLeftConf = 0.0;
      _joystickLeftPinch = 0.0;
      _joystickLeftActiveFinger = null;
      _joystickLeftPosture = VrHandPosture.unknown;
      _joystickLeftOpenness = 0.5;
      _joystickLeftMudra = null;
    }
  }

  /// Records live 3D hands from VRlizate Desktop Estación Faro (`C_PC`) so the
  /// Visor (`C1`), Joystick (`C3`), and Computer (`C_PC`) fuse cooperatively
  /// instead of blocking each other.
  void updateDesktopBeaconHands(
    VrTrackedHandsSnapshot? beaconHands, {
    required int timestampMicros,
  }) {
    if (beaconHands == null || !beaconHands.hasTrackedHand) {
      if (_lastPcUs < 0) return;
      _cachedMask = -1;
      _lastPcUs = _pcLeftCaptureUs = _pcRightCaptureUs = -1;
      _pcLeftVelocity = _pcRightVelocity = null;
      _pcLeftRaw = null;
      _pcRightRaw = null;
      _pcLeftConf = 0.0;
      _pcRightConf = 0.0;
      _pcLeftRaised = false;
      _pcRightRaised = false;
      _pcLeftIndexExtended = _pcRightIndexExtended = null;
      _pcLeftPinch = 0.0;
      _pcRightPinch = 0.0;
      _pcLeftActiveFinger = null;
      _pcRightActiveFinger = null;
      _pcLeftFingerStrengths = const <VrPinchFinger, double>{};
      _pcRightFingerStrengths = const <VrPinchFinger, double>{};
      _pcLeftMudra = null;
      _pcRightMudra = null;
      return;
    }
    _cachedMask = -1;
    _lastPcUs = timestampMicros;
    final l = beaconHands.left;
    if (l != null && l.isTracked) {
      _pcLeftRaw = l.headRelativeMeters;
      _pcLeftVelocity = l.velocityMetersPerSec;
      _pcLeftConf = l.confidence.clamp(0.0, 1.0);
      _pcLeftRaised = l.raised;
      final stamp = l.captureTimestampMicros ?? timestampMicros;
      final captureUs = stamp > timestampMicros ? -1 : stamp;
      // Dead reckoning can move a wrist, but cannot change its finger evidence.
      if (captureUs != _pcLeftCaptureUs) {
        _pcLeftCaptureUs = captureUs;
        _pcLeftIndexExtended = l.isIndexAiming ? true : l.indexExtended;
        _pcLeftPinch = l.maxPinchStrength;
        _pcLeftActiveFinger = l.activePinchFinger;
        _pcLeftFingerStrengths = l.resolvedFingerStrengths;
        _pcLeftMudra = l.multiViewMudraObservations.isNotEmpty
            ? l.multiViewMudraObservations.first
            : null;
      }
    } else {
      _pcLeftCaptureUs = -1;
      _pcLeftRaw = null;
      _pcLeftConf = 0.0;
      _pcLeftRaised = false;
      _pcLeftIndexExtended = null;
      _pcLeftPinch = 0.0;
      _pcLeftActiveFinger = null;
      _pcLeftFingerStrengths = const <VrPinchFinger, double>{};
      _pcLeftMudra = null;
    }

    final r = beaconHands.right;
    if (r != null && r.isTracked) {
      _pcRightRaw = r.headRelativeMeters;
      _pcRightVelocity = r.velocityMetersPerSec;
      _pcRightConf = r.confidence.clamp(0.0, 1.0);
      _pcRightRaised = r.raised;
      final stamp = r.captureTimestampMicros ?? timestampMicros;
      final captureUs = stamp > timestampMicros ? -1 : stamp;
      // Dead reckoning can move a wrist, but cannot change its finger evidence.
      if (captureUs != _pcRightCaptureUs) {
        _pcRightCaptureUs = captureUs;
        _pcRightIndexExtended = r.isIndexAiming ? true : r.indexExtended;
        _pcRightPinch = r.maxPinchStrength;
        _pcRightActiveFinger = r.activePinchFinger;
        _pcRightFingerStrengths = r.resolvedFingerStrengths;
        _pcRightMudra = r.multiViewMudraObservations.isNotEmpty
            ? r.multiViewMudraObservations.first
            : null;
      }
    } else {
      _pcRightCaptureUs = -1;
      _pcRightRaw = null;
      _pcRightConf = 0.0;
      _pcRightMudra = null;
      _pcRightRaised = false;
      _pcRightIndexExtended = null;
      _pcRightPinch = 0.0;
      _pcRightActiveFinger = null;
      _pcRightFingerStrengths = const <VrPinchFinger, double>{};
    }
  }

  // Learn a single offset for both wrists, once per new controller capture.
  // A predicted Faro position may animate the hand, never train calibration.
  void _alignJoystick(vm.Vector3? left, vm.Vector3? right,
      vm.Vector3? visorL, vm.Vector3? visorR, vm.Vector3? pcL, vm.Vector3? pcR) {
    if (_lastJoystickUs <= _lastAlignedJoystickUs) return;
    vm.Vector3? target;
    void observe(vm.Vector3? raw, double confidence, vm.Vector3? visor,
        double visorConf, int visorUs, vm.Vector3? pc, double pcConf, int pcUs) {
      if (raw == null || confidence < .35) return;
      final reference = visor ?? pc;
      if (reference == null || (visor != null ? visorConf : pcConf) < .45) return;
      final referenceUs = visor != null ? visorUs : pcUs;
      if (referenceUs < 0 || (_lastJoystickUs - referenceUs).abs() > _maxCameraSkewUs) return;
      final delta = reference - raw;
      if (delta.length > .55) return;
      // Don't move a reflection close enough to turn it into a valid vote.
      if (visor != null && pc != null &&
          ((visor + pc) * .5 - _aligned(raw)!).length > .32) {
        return;
      }
      target = target == null ? delta : (target! + delta) * .5;
    }
    observe(left, _joystickLeftConf, visorL, _visorLeftConf,
        _visorLeftCaptureUs, pcL, _pcLeftConf, _pcLeftCaptureUs);
    observe(right, _joystickHandConf, visorR, _visorRightConf,
        _visorRightCaptureUs, pcR, _pcRightConf, _pcRightCaptureUs);
    if (target == null) return;
    _lastAlignedJoystickUs = _lastJoystickUs;
    final alpha = _hasJoystickAlignment ? .14 : .45;
    _joystickToVisorOffset.addScaled(target! - _joystickToVisorOffset, alpha);
    _joystickToVisorOffset.clampScalar(-.42, .42);
    _hasJoystickAlignment = true;
  }

  vm.Vector3? _aligned(vm.Vector3? raw) =>
      raw != null && _hasJoystickAlignment ? raw + _joystickToVisorOffset : raw;

  ({
    vm.Vector3 pos,
    double conf,
    bool raised,
    int accepted,
    int fingers,
    bool lostPinch,
    double pcShare,
    double pinch,
    VrPinchFinger? activeFinger,
    Map<VrPinchFinger, double> fingerStrengths,
  })? _fuseSingleHand({
    required _WristHistory history,
    required int measured,
    required vm.Vector3? visorPos,
    required double visorConf,
    required double visorPinch,
    required VrPinchFinger? visorFinger,
    required Map<VrPinchFinger, double> visorFingerMap,
    required vm.Vector3? pcPos,
    required double pcConf,
    required bool pcRaised,
    required double pcPinch,
    required VrPinchFinger? pcFinger,
    required Map<VrPinchFinger, double> pcFingerMap,
    required vm.Vector3? joyPos,
    required double joyConf,
    required double joyPinch,
    required VrPinchFinger? joyFinger,
    required double externalPinch,
    bool visorAlreadyKinematicFiltered = false,
  }) {
    final obs = <({int id, vm.Vector3 pos, double weight, double conf})>[];
    if (visorPos != null) {
      obs.add((
        id: _visor,
        pos: visorPos,
        weight: visorConf * (_visorProfile.hasUltraWideFisheye ? 1.35 : 1.05),
        conf: visorConf,
      ));
    }
    if (pcPos != null) {
      obs.add((
        id: _faro,
        pos: pcPos,
        weight: pcConf * 1.15,
        conf: pcConf,
      ));
    }
    if (joyPos != null) {
      obs.add((
        id: _joystick,
        pos: joyPos,
        weight: joyConf * (_joystickUsesMediaPipe21 ? 0.95 : 0.70),
        conf: _joystickUsesMediaPipe21
            ? joyConf
            : (joyConf * 1.35).clamp(0.32, 0.78),
      ));
    }
    if (obs.isEmpty) {
      history.reset();
      return null;
    }

    // 3-camera outlier rejection: if 2 cameras agree closely and the 3rd
    // deviates by > 0.32 m (occluded limb / reflection), drop the outlier.
    // A stale wrist is useful for continuity only if there is no live view.
    // Do not let two stale predictions outvote one measured hand.
    var activeObs = obs;
    // A coarse visor blob has no new finger evidence and cannot advance
    // the held gesture clock of the paired controller.
    final coarsePair = obs.length == 2 && visorPos != null && joyPos != null &&
        _lastVisorUs != _lastMediaPipeHandsUs;
    if (!coarsePair && obs.length > 1 && obs.any((o) => measured & o.id != 0) &&
        obs.any((o) => measured & o.id == 0)) {
      activeObs = obs.where((o) => measured & o.id != 0).toList();
    }
    if (activeObs.length == 3) {
      final d01 = (obs[0].pos - obs[1].pos).length;
      final d02 = (obs[0].pos - obs[2].pos).length;
      final d12 = (obs[1].pos - obs[2].pos).length;
      int keepA = 0, keepB = 1, outlier = 2;
      if (d02 <= d01 && d02 <= d12) {
        keepA = 0;
        keepB = 2;
        outlier = 1;
      } else if (d12 <= d01 && d12 <= d02) {
        keepA = 1;
        keepB = 2;
        outlier = 0;
      }
      final mid = (obs[keepA].pos + obs[keepB].pos) * 0.5;
      if ((obs[outlier].pos - mid).length > 0.32) {
        activeObs = [obs[keepA], obs[keepB]];
      }
    }

    // Two cameras cannot form a majority. At distances beyond the maximum
    // calibration offset, prefer a confident visor to an unrelated reflection.
    if (activeObs.length == 2 && activeObs.first.id == _visor &&
        activeObs.first.conf >= .65 &&
        (activeObs.first.pos - activeObs.last.pos).length > .55) {
      activeObs = [activeObs.first];
    }
    var accepted = 0;
    var sumW = 0.0;
    final blended = vm.Vector3.zero();
    var maxConf = 0.0;
    for (final o in activeObs) {
      accepted |= o.id;
      blended.addScaled(o.pos, o.weight);
      sumW += o.weight;
      if (o.conf > maxConf) maxConf = o.conf;
    }
    blended.scale(1.0 / math.max(1e-4, sumW));
    // Avoid cascading a second One-Euro pass when 1D visor 21-pt landmarks
    // were already stabilized by VrHandKinematicSolver's world-space One-Euro.
    final smoothed = history.smooth(
      blended,
      accepted & _visor != 0 ? _lastVisorUs : -1,
      accepted & _joystick != 0 ? _lastJoystickUs : -1,
      accepted & _faro != 0 ? _lastPcUs : -1,
      prefiltered: visorAlreadyKinematicFiltered && accepted == _visor,
    );
    final multiCamBoost = activeObs.length > 1
        ? 0.05 * (activeObs.length - 1)
        : 0.0;
    final fusedConf = (maxConf + multiCamBoost).clamp(0.32, 0.99);

    // A spatial outlier must not vote for a different wrist. In particular,
    // never combine a predicted pinch with the time of a fresh open hand.
    final fingers = accepted & measured;
    int pressing = 0;
    final fusedFingers = <VrPinchFinger, double>{
      for (final f in VrPinchFinger.values) f: 0.0,
    };
    void mergeFingerMap(Map<VrPinchFinger, double> map, double fallbackScalar, VrPinchFinger? fallbackFinger) {
      if (map.isNotEmpty) {
        for (final entry in map.entries) {
          final v = entry.value.clamp(0.0, 1.0);
          if (v > (fusedFingers[entry.key] ?? 0.0)) {
            fusedFingers[entry.key] = v;
          }
        }
      } else if (fallbackScalar > 0.0) {
        final target = fallbackFinger ?? VrPinchFinger.indexFinger;
        final v = fallbackScalar.clamp(0.0, 1.0);
        if (v > (fusedFingers[target] ?? 0.0)) {
          fusedFingers[target] = v;
        }
      }
    }

    // Each source reports the peak across this wrist's four fingers. Losing
    // the only observer of a non-index pinch must cancel it just like index.
    const open = VrPinchTapAndTypeDetector.indexClickOpen;
    if (fingers & _visor != 0) {
      if (visorPinch >= open) pressing |= _visor;
      mergeFingerMap(visorFingerMap, visorPinch, visorFinger);
    }
    if (fingers & _faro != 0) {
      if (pcPinch >= open) pressing |= _faro;
      mergeFingerMap(pcFingerMap, pcPinch, pcFinger);
    }
    if (fingers & _joystick != 0 && joyPinch > 0.0) {
      if (joyPinch >= open) pressing |= _joystick;
      mergeFingerMap(const {}, joyPinch, joyFinger);
    }
    if (externalPinch > 0.0 && fingers != 0) {
      mergeFingerMap(const {}, externalPinch, VrPinchFinger.indexFinger);
    }

    var peakPinch = 0.0;
    VrPinchFinger? peakFinger;
    for (final entry in fusedFingers.entries) {
      if (entry.value > peakPinch) {
        peakPinch = entry.value;
        peakFinger = entry.key;
      }
    }
    if (peakPinch < 0.25) peakFinger = null;

    final raised = smoothed.y > -0.22 || (accepted & _faro != 0 && pcRaised);
    // Losing the only camera that observed a press is a cancellation, not
    // evidence that the fingers opened. Latch until a new observation.
    final lostPinch = history.pressedBy != 0 && history.pressedBy & fingers == 0;
    history.pressedBy = pressing;

    return (
      pos: smoothed,
      accepted: accepted,
      fingers: fingers,
      lostPinch: lostPinch,
      pcShare: accepted & _faro == 0 ? 0.0 : pcConf * 1.15 / sumW,
      conf: fusedConf,
      raised: raised,
      pinch: peakPinch,
      activeFinger: peakFinger,
      fingerStrengths: fusedFingers,
    );
  }

  /// Evaluates real-time Tri-Camera (`Visor C1 + Joystick C3 + Desktop Faro C_PC`)
  /// hand comparison, outlier-rejected 3D fusion, and anti-occlusion 4-finger
  /// Pinch voting, returning `null` only when no camera sees a fresh hand.
  VrTrackedHandsSnapshot? sampleFusedHands({
    required int nowMicros,
    double externalPinchStrength = 0.0,
    double projectionSeconds = 0,
  }) {
    bool fresh(int stamp) => stamp >= 0 && nowMicros >= stamp &&
        nowMicros - stamp <= freshnessMicros;
    bool optical(int stamp) => fresh(stamp) && nowMicros - stamp < 250000;
    final visorFresh = fresh(_lastVisorUs);
    final joyFresh = fresh(_lastJoystickUs);
    final pcFresh = fresh(_lastPcUs);
    final measuredLeft =
        (visorFresh && !_visorLeftInfilled && optical(_visorLeftCaptureUs) ? _visor : 0) |
        (pcFresh && optical(_pcLeftCaptureUs) ? _faro : 0) |
        (optical(_lastJoystickUs) ? _joystick : 0);
    final measuredRight =
        (visorFresh && !_visorRightInfilled && optical(_visorRightCaptureUs) ? _visor : 0) |
        (pcFresh && optical(_pcRightCaptureUs) ? _faro : 0) |
        (optical(_lastJoystickUs) ? _joystick : 0);
    final mask = (visorFresh ? _visor : 0) | (joyFresh ? _joystick : 0) |
        (pcFresh ? _faro : 0) | (measuredLeft << 3) | (measuredRight << 6);
    if (_cachedMask != mask || _cachedPinch != externalPinchStrength) {
      _cached = _fuseObservations(nowMicros, visorFresh, joyFresh, pcFresh,
          measuredLeft, measuredRight, externalPinchStrength);
      _cachedMask = mask;
      _cachedPinch = externalPinchStrength;
    }
    final sample = _cached;
    if (sample == null) return null;
    if (sample.timestampMicros == nowMicros && projectionSeconds == 0) return sample;
    // Only the visual pose advances. Neither hold clocks nor the calibration
    // filter depend on how often a menu, renderer or diagnostic reads them.
    return VrTrackedHandsSnapshot(
      timestampMicros: nowMicros,
      sourceLabel: sample.sourceLabel,
      left: sample.left?.projectMotion(projectionSeconds, moveTip: !_leftTipFromVisor),
      right: sample.right?.projectMotion(projectionSeconds, moveTip: !_rightTipFromVisor),
    );
  }

  // Use the same capture skew as alignment. Keep diagnostics independent
  // of which cameras won the vote, so a rejected reflection stays visible.
  List<VrHandCameraAgreement> _compareCameras({
    required int measuredLeft,
    required int measuredRight,
    required vm.Vector3? visorLeft,
    required vm.Vector3? visorRight,
    required vm.Vector3? joyLeft,
    required vm.Vector3? joyRight,
    required vm.Vector3? pcLeft,
    required vm.Vector3? pcRight,
  }) {
    final comparisons = <VrHandCameraAgreement>[];
    void compare(ControllerHand hand, int measured, vm.Vector3? visor,
        vm.Vector3? joy, vm.Vector3? pc, int visorUs, int pcUs) {
      void add(VrHandCameraPair pair, int mask, vm.Vector3? a, vm.Vector3? b,
          int skewUs) {
        if (measured & mask != mask || a == null || b == null ||
            skewUs.abs() > _maxCameraSkewUs) {
          return;
        }
        final meters = a.distanceTo(b);
        if (!meters.isFinite) return;
        comparisons.add((
          hand: hand,
          pair: pair,
          meters: meters,
          percent: ((1.0 - meters / .40).clamp(0.0, 1.0) * 100).round(),
        ));
      }
      add(VrHandCameraPair.visorJoystick, _visor | _joystick,
          visor, joy, visorUs - _lastJoystickUs);
      add(VrHandCameraPair.visorFaro, _visor | _faro,
          visor, pc, visorUs - pcUs);
      add(VrHandCameraPair.joystickFaro, _joystick | _faro,
          joy, pc, _lastJoystickUs - pcUs);
    }

    compare(ControllerHand.left, measuredLeft, visorLeft, joyLeft, pcLeft,
        _visorLeftCaptureUs, _pcLeftCaptureUs);
    compare(ControllerHand.right, measuredRight, visorRight, joyRight, pcRight,
        _visorRightCaptureUs, _pcRightCaptureUs);
    return List<VrHandCameraAgreement>.unmodifiable(comparisons);
  }

  VrTrackedHandsSnapshot? _fuseObservations(
    int nowMicros, bool visorFresh, bool joyFresh, bool pcFresh,
    int measuredLeft, int measuredRight, double externalPinchStrength,
  ) {
    final pcLeft = pcFresh ? _pcLeftRaw : null;
    final pcRight = pcFresh ? _pcRightRaw : null;
    final joyRightRaw = joyFresh ? _joystickHandRaw : null;
    final joyLeftRaw = joyFresh ? _joystickLeftRaw : null;

    // In 2D/3D multi-camera mode, never overlay a short FOV-edge visor infill
    // prediction when another camera (Joystick C3 or Desktop Faro C_PC) has a
    // live observation of that hand: hand off immediately at 0 ms!
    final visorLeft =
        visorFresh && !(_visorLeftInfilled && (joyLeftRaw != null || pcLeft != null))
        ? _visorLeftRaw
        : null;
    final visorRight =
        visorFresh && !(_visorRightInfilled && (joyRightRaw != null || pcRight != null))
        ? _visorRightRaw
        : null;

    if (measuredLeft & _joystick != 0) {
      _alignJoystick(
        joyLeftRaw, joyRightRaw,
        measuredLeft & _visor != 0 ? visorLeft : null,
        measuredRight & _visor != 0 ? visorRight : null,
        measuredLeft & _faro != 0 ? pcLeft : null,
        measuredRight & _faro != 0 ? pcRight : null,
      );
    }
    final joyRight = _aligned(joyRightRaw);
    final joyLeft = _aligned(joyLeftRaw);

    final nowTime = DateTime.fromMicrosecondsSinceEpoch(
      nowMicros > 0 ? nowMicros : 1,
    );

    final leftFused = _fuseSingleHand(
      history: _leftHistory,
      measured: measuredLeft,
      visorPos: visorLeft,
      visorConf: _visorLeftConf,
      visorPinch: _visorLeftPinch,
      visorFinger: _visorLeftActiveFinger,
      visorFingerMap: _visorLeftFingerStrengths,
      pcPos: pcLeft,
      pcConf: _pcLeftConf,
      pcRaised: _pcLeftRaised,
      pcPinch: _pcLeftPinch,
      pcFinger: _pcLeftActiveFinger,
      pcFingerMap: _pcLeftFingerStrengths,
      joyPos: joyLeft,
      joyConf: _joystickLeftConf,
      joyPinch: _joystickLeftPinch,
      joyFinger: _joystickLeftActiveFinger,
      externalPinch: 0.0,
      visorAlreadyKinematicFiltered:
          visorLeft != null && _visorLeftLandmarks21 != null,
    );

    final rightFused = _fuseSingleHand(
      history: _rightHistory,
      measured: measuredRight,
      visorPos: visorRight,
      visorConf: _visorRightConf,
      visorPinch: _visorRightPinch,
      visorFinger: _visorRightActiveFinger,
      visorFingerMap: _visorRightFingerStrengths,
      pcPos: pcRight,
      pcConf: _pcRightConf,
      pcRaised: _pcRightRaised,
      pcPinch: _pcRightPinch,
      pcFinger: _pcRightActiveFinger,
      pcFingerMap: _pcRightFingerStrengths,
      joyPos: joyRight,
      joyConf: _joystickHandConf,
      joyPinch: _joystickRightPinch,
      joyFinger: _joystickRightActiveFinger,
      externalPinch: externalPinchStrength.clamp(0.0, 1.0),
      visorAlreadyKinematicFiltered:
          visorRight != null && _visorRightLandmarks21 != null,
    );

    final hasVisor = visorLeft != null || visorRight != null;
    final hasJoy = joyLeft != null || joyRight != null;
    final hasPc = pcLeft != null || pcRight != null;
    final camCount = (hasVisor ? 1 : 0) + (hasJoy ? 1 : 0) + (hasPc ? 1 : 0);

    final agreements = camCount < 2
        ? const <VrHandCameraAgreement>[]
        : _compareCameras(
            measuredLeft: measuredLeft,
            measuredRight: measuredRight,
            visorLeft: visorLeft,
            visorRight: visorRight,
            joyLeft: joyLeft,
            joyRight: joyRight,
            pcLeft: pcLeft,
            pcRight: pcRight,
          );
    final worst = agreements.isEmpty
        ? null
        : agreements.reduce((a, b) => a.meters >= b.meters ? a : b);
    final agreementLabel = worst == null
        ? 'Sin comparación'
        : 'Coincidencia ${worst.percent}% '
            '(Δ${agreements.length > 1 ? ' máx.' : ''} ${(worst.meters * 100).round()} cm)';

    final String fusionMode;
    final String sourceLabel;
    if (hasVisor && hasJoy && hasPc) {
      fusionMode = 'tri_camera_3d';
      sourceLabel = 'Fusión Tri-Cámara (Visor + Joystick + PC Faro)';
    } else if (hasVisor && hasPc) {
      fusionMode = 'visor_pc_fusion';
      sourceLabel = _visorProfile.hasUltraWideFisheye
          ? 'Fusión Visor Fisheye + PC Faro'
          : 'Fusión Visor + PC Faro';
    } else if (hasVisor && hasJoy) {
      fusionMode = 'fusion_2d';
      sourceLabel = _visorProfile.hasUltraWideFisheye
          ? 'Fusión Visor Fisheye + Joystick 2D'
          : 'Fusión Visor + Joystick 2D';
    } else if (hasPc && hasJoy) {
      fusionMode = 'pc_joystick_fusion';
      sourceLabel = 'Fusión PC Faro + Joystick';
    } else if (hasVisor) {
      fusionMode = 'visor_only';
      sourceLabel = _visorProfile.hasUltraWideFisheye
          ? 'Visor Fisheye (${_visorProfile.horizontalFovDeg.round()}°)'
          : 'Visor Estándar (${_visorProfile.horizontalFovDeg.round()}°)';
    } else if (hasPc) {
      fusionMode = 'pc_only';
      sourceLabel = 'Estación Faro Desktop IA';
    } else if (hasJoy) {
      fusionMode = 'joystick_only';
      sourceLabel = _joystickUsesMediaPipe21
          ? 'Cámara Joystick 21 pts'
          : 'Cámara Joystick 2D';
    } else {
      fusionMode = 'idle';
      sourceLabel = 'Sin manos activas';
    }

    VrHandPosture fusePosture(
      VrHandPosture visorP,
      bool hasVisorHand,
      VrHandPosture joyP,
      bool hasJoyHand,
      double pinch,
      double indexPinch,
    ) {
      final observed = hasVisorHand && visorP != VrHandPosture.unknown
          ? visorP
          : hasJoyHand ? joyP : VrHandPosture.unknown;
      // A folded middle finger can touch the thumb while the index points.
      // Keep that secondary contact available to vMudras without hiding aim.
      if (observed == VrHandPosture.fist ||
          (observed == VrHandPosture.pointing && indexPinch < 0.68)) {
        return observed;
      }
      return pinch >= 0.68 ? VrHandPosture.pinch : observed;
    }

    final visorLeftVotes = ((leftFused?.fingers ?? 0) & _visor) != 0;
    final joyLeftVotes = ((leftFused?.fingers ?? 0) & _joystick) != 0;
    final pcLeftVotes = ((leftFused?.fingers ?? 0) & _faro) != 0;
    final visorRightVotes = ((rightFused?.fingers ?? 0) & _visor) != 0;
    final joyRightVotes = ((rightFused?.fingers ?? 0) & _joystick) != 0;
    final pcRightVotes = ((rightFused?.fingers ?? 0) & _faro) != 0;
    final fusedLeftPosture = fusePosture(
      _visorLeftPosture,
      visorLeftVotes,
      _joystickLeftPosture,
      joyLeftVotes,
      leftFused?.pinch ?? 0.0,
      leftFused?.fingerStrengths[VrPinchFinger.indexFinger] ?? 0.0,
    );
    final fusedRightPosture = fusePosture(
      _visorRightPosture,
      visorRightVotes,
      _joystickRightPosture,
      joyRightVotes,
      rightFused?.pinch ?? 0.0,
      rightFused?.fingerStrengths[VrPinchFinger.indexFinger] ?? 0.0,
    );
    final fusedLeftOpenness = visorLeftVotes && joyLeftVotes
        ? (_visorLeftOpenness * 0.6 + _joystickLeftOpenness * 0.4)
        : (visorLeftVotes
              ? _visorLeftOpenness
              : (joyLeftVotes ? _joystickLeftOpenness : 0.5));
    final fusedRightOpenness = visorRightVotes && joyRightVotes
        ? (_visorRightOpenness * 0.6 + _joystickRightOpenness * 0.4)
        : (visorRightVotes
              ? _visorRightOpenness
              : (joyRightVotes ? _joystickRightOpenness : 0.5));

    final gestureTags = <String>[
      if (leftFused != null && fusedLeftPosture != VrHandPosture.unknown)
        'I:${fusedLeftPosture.emoji}',
      if (rightFused != null && fusedRightPosture != VrHandPosture.unknown)
        'D:${fusedRightPosture.emoji}',
    ];
    final gestureSuffix =
        gestureTags.isNotEmpty ? ' · ${gestureTags.join(' ')}' : '';

    final baseSummaryBadge = switch (fusionMode) {
      'tri_camera_3d' => 'Tri-Cámara Visor+Joystick+PC · $agreementLabel',
      'visor_pc_fusion' => 'Visor+PC Faro · $agreementLabel',
      'fusion_2d' => 'Visor+Joystick · $agreementLabel',
      'pc_joystick_fusion' => 'PC Faro+Joystick · $agreementLabel',
      'visor_only' =>
        _visorProfile.hasUltraWideFisheye
            ? 'Solo Visor Fisheye ${_visorProfile.horizontalFovDeg.round()}°'
            : 'Solo Visor Estándar ${_visorProfile.horizontalFovDeg.round()}°',
      'pc_only' => 'Solo Estación Faro PC (manos fuera de FOV Visor)',
      'joystick_only' => _joystickUsesMediaPipe21
          ? 'Joystick 2D · 21 pts (manos abajo)'
          : 'Joystick 2D (fuera de FOV Visor)',
      _ => 'Sin manos activas en cámaras 2D',
    };
    final summaryBadge = '$baseSummaryBadge$gestureSuffix';

    _latestComparison = VrDualDeviceHandComparison(
      visorProfile: _visorProfile,
      visorSeesLeft: visorLeft != null,
      visorSeesRight: visorRight != null,
      joystickSeesHand: joyRight != null,
      joystickSeesLeft: joyLeft != null,
      pcSeesLeft: pcLeft != null,
      pcSeesRight: pcRight != null,
      activeCameraCount: camCount,
      joystickCameraRole: _joystickRole,
      visorLeftMeters: visorLeft?.clone(),
      joystickLeftMeters: joyLeft?.clone(),
      pcLeftMeters: pcLeft?.clone(),
      visorRightMeters: visorRight?.clone(),
      joystickRightMeters: joyRight?.clone(),
      pcRightMeters: pcRight?.clone(),
      fusedLeftMeters: leftFused?.pos.clone(),
      fusedRightMeters: rightFused?.pos.clone(),
      agreements: agreements,
      agreementMeters: worst?.meters,
      agreementPercent: worst?.percent,
      activeFusionMode: fusionMode,
      summaryBadge: summaryBadge,
      timestampMicros: nowMicros,
      fusedLeftPosture: fusedLeftPosture,
      fusedRightPosture: fusedRightPosture,
      joystickLeftPosture: joyLeft != null
          ? _joystickLeftPosture
          : VrHandPosture.unknown,
      joystickRightPosture: joyRight != null
          ? _joystickRightPosture
          : VrHandPosture.unknown,
    );

    if (leftFused == null && rightFused == null) return null;

    final mpActive =
        (visorLeft != null && _visorLeftLandmarks21 != null) ||
        (visorRight != null && _visorRightLandmarks21 != null) ||
        (hasJoy && _joystickUsesMediaPipe21);
    final effectiveSourceLabel = mpActive && !sourceLabel.contains('21 pts')
        ? '$sourceLabel · 21 pts'
        : sourceLabel;
    // Pinch tips from 21-pt Visor landmarks already went through
    // kinematicSolver.worldPinchFilter; avoid a second One-Euro cascade.
    _leftTipFromVisor = ((leftFused?.accepted ?? 0) & _visor) != 0 &&
        _visorLeftPinchTipRaw != null;
    _rightTipFromVisor = ((rightFused?.accepted ?? 0) & _visor) != 0 &&
        _visorRightPinchTipRaw != null;
    final leftPinchTip = _leftTipFromVisor
        ? (_visorLeftLandmarks21 != null
              ? _visorLeftPinchTipRaw!
              : _leftPinchTipFilter.filter(_visorLeftPinchTipRaw!, nowTime))
        : leftFused?.pos;
    final rightPinchTip = _rightTipFromVisor
        ? (_visorRightLandmarks21 != null
              ? _visorRightPinchTipRaw!
              : _rightPinchTipFilter.filter(_visorRightPinchTipRaw!, nowTime))
        : rightFused?.pos;

    // Keep true timestamps for visual continuity across visor infill. An
    // unmeasured source must never acquire a different camera's timestamp.
    ({int latest, int shared}) captures(
        int accepted, int measured, int visor, int faro, bool lostPinch) {
      final v = accepted & _visor != 0 ? visor : -1;
      final j = accepted & _joystick != 0 ? _lastJoystickUs : -1;
      final f = measured & _faro != 0 ? faro : -1;
      final latest = math.max(v, math.max(j, f));
      var shared = latest;
      if (v >= 0 && (measured & _visor != 0 || !_joystickUsesMediaPipe21)) {
        shared = math.min(shared, v);
      }
      if (j >= 0 && (measured & _joystick != 0 ||
          (measured & _visor != 0 && _lastVisorUs != _lastMediaPipeHandsUs))) {
        shared = math.min(shared, j);
      }
      if (f >= 0) shared = math.min(shared, f);
      // A frozen controller packet keeps its original (expired) clock for
      // telemetry. Never substitute a fresh stamp for a lost pressing source.
      final predicted = measured == 0 && nowMicros - shared < 250000;
      return (latest: latest, shared: lostPinch || predicted ? -1 : shared);
    }
    final leftCaptures = captures(leftFused?.accepted ?? 0, leftFused?.fingers ?? 0,
        _visorLeftCaptureUs, _pcLeftCaptureUs, leftFused?.lostPinch ?? false);
    final rightCaptures = captures(rightFused?.accepted ?? 0, rightFused?.fingers ?? 0,
        _visorRightCaptureUs, _pcRightCaptureUs, rightFused?.lostPinch ?? false);

    return VrTrackedHandsSnapshot(
      left: leftFused == null
          ? null
          : VrTrackedHandSample(
              captureTimestampMicros: leftCaptures.latest,
              holdCaptureTimestampMicros: leftCaptures.shared,
              indexExtended: pcLeftVotes ? _pcLeftIndexExtended : null,
              requireIndexEvidence: pcLeftVotes &&
                  _pcLeftPinch >= VrPinchTapAndTypeDetector.indexClickOpen,
              headRelativeMeters: leftFused.pos,
              velocityMetersPerSec: leftFused.pcShare > 0
                  ? _pcLeftVelocity! * leftFused.pcShare : null,
              pinchTipHeadRelativeMeters: leftPinchTip,
              primaryPinchTipHeadRelativeMeters: visorLeftVotes
                  ? _primaryPinchTip(
                      leftFused.activeFinger,
                      _visorLeftFingerStrengths,
                      _visorLeftLandmarks21,
                      _visorLeftWorldLandmarks21,
                      _visorLeftDepthMeters,
                    )
                  : null,
              hasMeasuredTip: visorLeftVotes && _leftTipFromVisor &&
                  _visorLeftTipLocalized,
              palmDepthMeters: (-leftFused.pos.z).abs(),
              confidence: leftFused.conf,
              raised: leftFused.raised,
              pinchStrength: leftFused.pinch,
              activePinchFinger: leftFused.activeFinger,
              posture: fusedLeftPosture,
              openness: fusedLeftOpenness,
              fingerPinchStrengths: leftFused.fingerStrengths,
              landmarks21Normalized: visorLeftVotes
                  ? _visorLeftLandmarks21
                  : null,
              worldLandmarks21: visorLeftVotes
                  ? _visorLeftWorldLandmarks21
                  : null,
              multiViewMudraObservations: <VrCompactMudraSample>[
                if (joyLeftVotes && _joystickLeftMudra != null)
                  _joystickLeftMudra!,
                if (pcLeftVotes && _pcLeftMudra != null) _pcLeftMudra!,
              ],
            ),
      right: rightFused == null
          ? null
          : VrTrackedHandSample(
              captureTimestampMicros: rightCaptures.latest,
              holdCaptureTimestampMicros: rightCaptures.shared,
              indexExtended: pcRightVotes ? _pcRightIndexExtended : null,
              requireIndexEvidence: pcRightVotes &&
                  _pcRightPinch >= VrPinchTapAndTypeDetector.indexClickOpen,
              headRelativeMeters: rightFused.pos,
              velocityMetersPerSec: rightFused.pcShare > 0
                  ? _pcRightVelocity! * rightFused.pcShare : null,
              pinchTipHeadRelativeMeters: rightPinchTip,
              primaryPinchTipHeadRelativeMeters: visorRightVotes
                  ? _primaryPinchTip(
                      rightFused.activeFinger,
                      _visorRightFingerStrengths,
                      _visorRightLandmarks21,
                      _visorRightWorldLandmarks21,
                      _visorRightDepthMeters,
                    )
                  : null,
              hasMeasuredTip: visorRightVotes && _rightTipFromVisor &&
                  _visorRightTipLocalized,
              palmDepthMeters: (-rightFused.pos.z).abs(),
              confidence: rightFused.conf,
              raised: rightFused.raised,
              pinchStrength: rightFused.pinch,
              activePinchFinger: rightFused.activeFinger,
              posture: fusedRightPosture,
              openness: fusedRightOpenness,
              fingerPinchStrengths: rightFused.fingerStrengths,
              landmarks21Normalized: visorRightVotes
                  ? _visorRightLandmarks21
                  : null,
              worldLandmarks21: visorRightVotes
                  ? _visorRightWorldLandmarks21
                  : null,
              multiViewMudraObservations: <VrCompactMudraSample>[
                if (joyRightVotes && _joystickRightMudra != null)
                  _joystickRightMudra!,
                if (pcRightVotes && _pcRightMudra != null) _pcRightMudra!,
              ],
            ),
      timestampMicros: nowMicros,
      sourceLabel: effectiveSourceLabel,
    );
  }

  /// Drop only local optical evidence on a sensor pause. Other devices can
  /// continue to provide observed hands during a local thermal cooldown.
  void clearVisorHands() {
    _cachedMask = -1;
    _lastVisorUs = _lastMediaPipeHandsUs = -1;
    _visorLeftCaptureUs = _visorRightCaptureUs = -1;
    _visorLeftInfilled = _visorRightInfilled = false;
    _visorLeftTipLocalized = _visorRightTipLocalized = false;
    _hasLeftDepth = _hasRightDepth = false;
    _visorLeftRaw = _visorRightRaw = null;
    _visorLeftPinchTipRaw = _visorRightPinchTipRaw = null;
    _visorLeftLandmarks21 = _visorRightLandmarks21 = null;
    _visorLeftWorldLandmarks21 = _visorRightWorldLandmarks21 = null;
    _leftPinchTipFilter.reset();
    _rightPinchTipFilter.reset();
    kinematicSolver.reset();
  }

  void reset() {
    _cachedMask = -1;
    _cached = null;
    _lastAlignedJoystickUs = -1;
    _pcLeftVelocity = _pcRightVelocity = null;
    _leftHistory.reset();
    _rightHistory.reset();
    _leftPinchTipFilter.reset();
    _rightPinchTipFilter.reset();
    kinematicSolver.reset();
    _visorLeftInfilled = false;
    _visorRightInfilled = false;
    _lastHeadPos = null;
    _lastHeadOrientation = null;
    _joystickLeftMudra = null;
    _joystickRightMudra = null;
    _pcLeftMudra = null;
    _pcRightMudra = null;
    _visorLeftRaw = null;
    _visorRightRaw = null;
    _visorLeftPinchTipRaw = null;
    _visorRightPinchTipRaw = null;
    _visorLeftTipLocalized = _visorRightTipLocalized = false;
    _hasLeftDepth = false;
    _hasRightDepth = false;
    _visorLeftDepthMeters = 0.52;
    _visorRightDepthMeters = 0.52;
    _joystickHandRaw = null;
    _joystickLeftRaw = null;
    _joystickHandConf = 0.0;
    _joystickLeftConf = 0.0;
    _joystickRightPinch = 0.0;
    _joystickLeftPinch = 0.0;
    _joystickRightActiveFinger = null;
    _joystickLeftActiveFinger = null;
    _joystickRightPosture = VrHandPosture.unknown;
    _joystickLeftPosture = VrHandPosture.unknown;
    _joystickRightOpenness = 0.5;
    _joystickLeftOpenness = 0.5;
    _visorLeftPosture = VrHandPosture.unknown;
    _visorRightPosture = VrHandPosture.unknown;
    _visorLeftOpenness = 0.5;
    _visorRightOpenness = 0.5;
    _joystickUsesMediaPipe21 = false;
    _joystickToVisorOffset.setZero();
    _hasJoystickAlignment = false;
    _pcLeftRaw = null;
    _pcRightRaw = null;
    _pcLeftConf = 0.0;
    _pcRightConf = 0.0;
    _pcLeftRaised = false;
    _pcRightRaised = false;
    _pcLeftIndexExtended = _pcRightIndexExtended = null;
    _pcLeftPinch = 0.0;
    _pcRightPinch = 0.0;
    _pcLeftActiveFinger = null;
    _pcRightActiveFinger = null;
    _pcLeftFingerStrengths = const <VrPinchFinger, double>{};
    _pcRightFingerStrengths = const <VrPinchFinger, double>{};
    _visorLeftConf = 0.0;
    _visorRightConf = 0.0;
    _visorLeftPinch = 0.0;
    _visorRightPinch = 0.0;
    _visorLeftActiveFinger = null;
    _visorRightActiveFinger = null;
    _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
    _visorRightFingerStrengths = const <VrPinchFinger, double>{};
    _visorLeftLandmarks21 = null;
    _visorRightLandmarks21 = null;
    _visorLeftWorldLandmarks21 = null;
    _visorRightWorldLandmarks21 = null;
    _lastMediaPipeHandsUs = -1;
    _lastVisorUs = -1;
    _visorLeftCaptureUs = -1;
    _visorRightCaptureUs = -1;
    _lastJoystickUs = -1;
    _lastPcUs = -1;
    _pcLeftCaptureUs = -1;
    _pcRightCaptureUs = -1;
    _latestComparison = null;
  }
}

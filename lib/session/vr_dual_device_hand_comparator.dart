import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart'
    show ControllerHand, OneEuroFilter, VrHandLandmarks21, VrPinchFinger;
import 'package:vrlizate_scene/vrlizate_scene.dart'
    show VrTrackedHandSample, VrTrackedHandsSnapshot;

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

/// Real-time comparison snapshot between the Visor world camera (Fisheye or
/// Standard) and the paired 2D Joystick phone cameras.
final class VrDualDeviceHandComparison {
  const VrDualDeviceHandComparison({
    required this.visorProfile,
    required this.visorSeesLeft,
    required this.visorSeesRight,
    required this.joystickSeesHand,
    required this.joystickCameraRole,
    required this.visorRightMeters,
    required this.joystickRightMeters,
    required this.fusedLeftMeters,
    required this.fusedRightMeters,
    required this.agreementMeters,
    required this.agreementPercent,
    required this.activeFusionMode,
    required this.summaryBadge,
    required this.timestampMicros,
  });

  final VrCameraFovProfile visorProfile;
  final bool visorSeesLeft;
  final bool visorSeesRight;
  final bool joystickSeesHand;
  final String joystickCameraRole;
  final vm.Vector3? visorRightMeters;
  final vm.Vector3? joystickRightMeters;
  final vm.Vector3? fusedLeftMeters;
  final vm.Vector3? fusedRightMeters;
  final double? agreementMeters;
  final int? agreementPercent;
  final String activeFusionMode;
  final String summaryBadge;
  final int timestampMicros;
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

  final OneEuroFilter _leftFilter = OneEuroFilter(minCutoff: 3.4, beta: 0.18);
  final OneEuroFilter _rightFilter = OneEuroFilter(minCutoff: 3.4, beta: 0.18);
  final OneEuroFilter _leftPinchTipFilter = OneEuroFilter(
    minCutoff: 3.8,
    beta: 0.22,
  );
  final OneEuroFilter _rightPinchTipFilter = OneEuroFilter(
    minCutoff: 3.8,
    beta: 0.22,
  );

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
  int _lastMediaPipeHandsUs = -1;
  int _lastVisorUs = -1;

  vm.Vector3? _joystickHandRaw;
  double _joystickHandConf = 0.0;
  String _joystickRole = 'front_upper';
  int _lastJoystickUs = -1;

  VrDualDeviceHandComparison? _latestComparison;

  VrCameraFovProfile get visorProfile => _visorProfile;
  VrDualDeviceHandComparison? get latestComparison => _latestComparison;

  void updateVisorCameraProfile(VrCameraFovProfile profile) {
    _visorProfile = profile;
  }

  void updateVisorCameraDevices(List<dynamic>? devices) {
    _visorProfile = VrCameraFovProfile.fromCameraDevices(devices);
  }

  /// Estimates real metric distance (`Z`, meters) from the Visor camera to a
  /// tracked 21-point hand using anatomical palm span (`wrist(0) <-> middleMCP(9)`
  /// ≈ `0.088 m`) and the verified camera horizontal FOV, optionally fused with
  /// ARCore hardware depth when present.
  double _estimatePalmDepthMeters(
    VrHandLandmarks21 hand,
    double? measuredDepthMeters,
  ) {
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
    if (measuredDepthMeters != null &&
        measuredDepthMeters.isFinite &&
        measuredDepthMeters >= 0.25 &&
        measuredDepthMeters <= 1.35) {
      return (measuredDepthMeters * 0.65 + palmEst * 0.35).clamp(0.24, 1.35);
    }
    return palmEst;
  }

  /// Records native 21-point MediaPipe `HandLandmarker` hands from the Visor
  /// camera, computing scale-invariant 4-finger pinch strengths, live metric
  /// palm-span depth (`Z`), exact 3D pinch-tip coordinates, and full landmark
  /// skeletons for Pinch Tap, 3D Pinch-Grab, Air Paint, and Wordsphere PinchType.
  void updateVisorLandmarkedHands({
    required int timestampMicros,
    required List<VrHandLandmarks21> hands,
    double? measuredDepthMeters,
  }) {
    _lastVisorUs = timestampMicros;
    _lastMediaPipeHandsUs = timestampMicros;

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
      final rawDepth = _estimatePalmDepthMeters(left, measuredDepthMeters);
      _visorLeftDepthMeters = _hasLeftDepth
          ? (_visorLeftDepthMeters * 0.55 + rawDepth * 0.45)
          : rawDepth;
      _hasLeftDepth = true;
      final uv = left.palmCenterUv;
      _visorLeftRaw = _visorProfile.projectUvToHeadRelativeMeters(
        uv.x,
        uv.y,
        depthMeters: _visorLeftDepthMeters,
      );
      final thumbTip = left.landmarks[4];
      final indexTip = left.landmarks[8];
      _visorLeftPinchTipRaw = _visorProfile.projectUvToHeadRelativeMeters(
        (thumbTip.x + indexTip.x) * 0.5,
        (thumbTip.y + indexTip.y) * 0.5,
        depthMeters: _visorLeftDepthMeters,
      );
      _visorLeftConf = left.confidence.clamp(0.35, 1.0);
      _visorLeftFingerStrengths = left.allPinchStrengths;
      _visorLeftActiveFinger = left.dominantPinchFinger;
      _visorLeftPinch = left.maxPinchStrength;
      _visorLeftLandmarks21 = left.landmarks;
    } else {
      _visorLeftRaw = null;
      _visorLeftPinchTipRaw = null;
      _hasLeftDepth = false;
      _visorLeftConf = 0.0;
      _visorLeftPinch = 0.0;
      _visorLeftActiveFinger = null;
      _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
      _visorLeftLandmarks21 = null;
    }

    if (right != null) {
      final rawDepth = _estimatePalmDepthMeters(right, measuredDepthMeters);
      _visorRightDepthMeters = _hasRightDepth
          ? (_visorRightDepthMeters * 0.55 + rawDepth * 0.45)
          : rawDepth;
      _hasRightDepth = true;
      final uv = right.palmCenterUv;
      _visorRightRaw = _visorProfile.projectUvToHeadRelativeMeters(
        uv.x,
        uv.y,
        depthMeters: _visorRightDepthMeters,
      );
      final thumbTip = right.landmarks[4];
      final indexTip = right.landmarks[8];
      _visorRightPinchTipRaw = _visorProfile.projectUvToHeadRelativeMeters(
        (thumbTip.x + indexTip.x) * 0.5,
        (thumbTip.y + indexTip.y) * 0.5,
        depthMeters: _visorRightDepthMeters,
      );
      _visorRightConf = right.confidence.clamp(0.35, 1.0);
      _visorRightFingerStrengths = right.allPinchStrengths;
      _visorRightActiveFinger = right.dominantPinchFinger;
      _visorRightPinch = right.maxPinchStrength;
      _visorRightLandmarks21 = right.landmarks;
    } else {
      _visorRightRaw = null;
      _visorRightPinchTipRaw = null;
      _hasRightDepth = false;
      _visorRightConf = 0.0;
      _visorRightPinch = 0.0;
      _visorRightActiveFinger = null;
      _visorRightFingerStrengths = const <VrPinchFinger, double>{};
      _visorRightLandmarks21 = null;
    }
  }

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

    _lastVisorUs = timestampMicros;
    if (leftUv != null && leftConfidence >= 0.25) {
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
    } else {
      _visorLeftRaw = null;
      _visorLeftConf = 0.0;
      _visorLeftPinch = 0.0;
      _visorLeftActiveFinger = null;
      _visorLeftFingerStrengths = const <VrPinchFinger, double>{};
      _visorLeftLandmarks21 = null;
    }

    if (rightUv != null && rightConfidence >= 0.25) {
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
    } else {
      _visorRightRaw = null;
      _visorRightConf = 0.0;
      _visorRightPinch = 0.0;
      _visorRightActiveFinger = null;
      _visorRightFingerStrengths = const <VrPinchFinger, double>{};
      _visorRightLandmarks21 = null;
    }
  }

  /// Records a live observation received from the paired 2D Joystick phone's
  /// camera (`C2` rear / `C3` front upward) so we can compare and fuse in real
  /// time against what the Visor lens sees.
  void updateJoystickObservation({
    required int timestampMicros,
    vm.Vector2? handUv,
    double confidence = 0.0,
    String cameraRole = 'front_upper',
    double? acousticRangeMeters,
  }) {
    _lastJoystickUs = timestampMicros;
    _joystickRole = cameraRole;
    if (handUv != null && confidence >= 0.20) {
      final depth = (acousticRangeMeters != null &&
              acousticRangeMeters.isFinite &&
              acousticRangeMeters >= 0.25 &&
              acousticRangeMeters <= 1.35)
          ? acousticRangeMeters
          : 0.60;
      // Upward joystick camera sits ~30 cm below eye level looking slightly up.
      _joystickHandRaw = vm.Vector3(
        ((handUv.x - 0.5) * 0.56).clamp(-0.62, 0.62),
        ((0.5 - handUv.y) * 0.42 - 0.14).clamp(-0.46, 0.36),
        -depth,
      );
      _joystickHandConf = confidence.clamp(0.0, 1.0);
    } else {
      _joystickHandRaw = null;
      _joystickHandConf = 0.0;
    }
  }

  /// Evaluates real-time Visor vs Joystick 2D hand comparison and returns the
  /// fused [VrTrackedHandsSnapshot] (`null` when neither camera sees a fresh hand).
  VrTrackedHandsSnapshot? sampleFusedHands({
    required int nowMicros,
    double externalPinchStrength = 0.0,
  }) {
    final visorFresh =
        _lastVisorUs >= 0 && (nowMicros - _lastVisorUs) <= freshnessMicros;
    final joyFresh =
        _lastJoystickUs >= 0 && (nowMicros - _lastJoystickUs) <= freshnessMicros;

    final visorLeft = visorFresh ? _visorLeftRaw : null;
    final visorRight = visorFresh ? _visorRightRaw : null;
    final joyRight = joyFresh ? _joystickHandRaw : null;

    final nowTime = DateTime.fromMicrosecondsSinceEpoch(
      nowMicros > 0 ? nowMicros : 1,
    );

    vm.Vector3? fusedLeft;
    double leftConf = 0.0;
    if (visorLeft != null) {
      fusedLeft = _leftFilter.filter(visorLeft, nowTime);
      leftConf = _visorLeftConf;
    }

    vm.Vector3? fusedRight;
    double rightConf = 0.0;
    double? agreementMeters;
    int? agreementPct;
    String fusionMode = 'idle';
    String sourceLabel = _visorProfile.hasUltraWideFisheye
        ? 'Visor Fisheye (${_visorProfile.horizontalFovDeg.round()}°)'
        : 'Visor Estándar (${_visorProfile.horizontalFovDeg.round()}°)';

    if (visorRight != null && joyRight != null) {
      agreementMeters = (visorRight - joyRight).length;
      // 0 cm delta -> 100%, 40 cm+ delta -> 0%.
      agreementPct = ((1.0 - agreementMeters / 0.40).clamp(0.0, 1.0) * 100)
          .round();
      // Weight Visor higher when it has hardware Ultra-Wide/Fisheye coverage.
      final visorWeight =
          _visorRightConf * (_visorProfile.hasUltraWideFisheye ? 1.35 : 1.0);
      final joyWeight = _joystickHandConf * 0.85;
      final sumW = math.max(1e-4, visorWeight + joyWeight);
      final blended = (visorRight * visorWeight + joyRight * joyWeight) / sumW;
      fusedRight = _rightFilter.filter(blended, nowTime);
      rightConf = math.max(_visorRightConf, _joystickHandConf * 1.15).clamp(
        0.35,
        0.95,
      );
      fusionMode = 'fusion_2d';
      sourceLabel = _visorProfile.hasUltraWideFisheye
          ? 'Fusión Visor Fisheye + Joystick 2D'
          : 'Fusión Visor + Joystick 2D';
    } else if (visorRight != null) {
      fusedRight = _rightFilter.filter(visorRight, nowTime);
      rightConf = _visorRightConf;
      fusionMode = 'visor_only';
    } else if (joyRight != null) {
      fusedRight = _rightFilter.filter(joyRight, nowTime);
      rightConf = (_joystickHandConf * 1.35).clamp(0.32, 0.78);
      fusionMode = 'joystick_only';
      sourceLabel = 'Cámara Joystick 2D';
    } else if (fusedLeft != null) {
      fusionMode = 'visor_only';
    }

    final summaryBadge = switch (fusionMode) {
      'fusion_2d' =>
        'Visor+Joystick · Coincidencia $agreementPct% (Δ ${(agreementMeters! * 100).round()} cm)',
      'visor_only' =>
        _visorProfile.hasUltraWideFisheye
            ? 'Solo Visor Fisheye ${_visorProfile.horizontalFovDeg.round()}°'
            : 'Solo Visor Estándar ${_visorProfile.horizontalFovDeg.round()}°',
      'joystick_only' => 'Solo Cámara Joystick 2D (fuera de FOV Visor)',
      _ => 'Sin manos activas en cámaras 2D',
    };

    _latestComparison = VrDualDeviceHandComparison(
      visorProfile: _visorProfile,
      visorSeesLeft: visorLeft != null,
      visorSeesRight: visorRight != null,
      joystickSeesHand: joyRight != null,
      joystickCameraRole: _joystickRole,
      visorRightMeters: visorRight?.clone(),
      joystickRightMeters: joyRight?.clone(),
      fusedLeftMeters: fusedLeft?.clone(),
      fusedRightMeters: fusedRight?.clone(),
      agreementMeters: agreementMeters,
      agreementPercent: agreementPct,
      activeFusionMode: fusionMode,
      summaryBadge: summaryBadge,
      timestampMicros: nowMicros,
    );

    if (fusedLeft == null && fusedRight == null) return null;

    final effectiveRightPinch = math.max(
      _visorRightPinch,
      externalPinchStrength.clamp(0.0, 1.0),
    );
    final mpActive =
        _lastMediaPipeHandsUs >= 0 &&
        (nowMicros - _lastMediaPipeHandsUs) <= freshnessMicros;
    final effectiveSourceLabel = mpActive
        ? '$sourceLabel · 21 pts MediaPipe'
        : sourceLabel;
    final leftPinchTip = visorFresh && _visorLeftPinchTipRaw != null
        ? _leftPinchTipFilter.filter(_visorLeftPinchTipRaw!, nowTime)
        : fusedLeft;
    final rightPinchTip = visorFresh && _visorRightPinchTipRaw != null
        ? _rightPinchTipFilter.filter(_visorRightPinchTipRaw!, nowTime)
        : fusedRight;
    return VrTrackedHandsSnapshot(
      left: fusedLeft == null
          ? null
          : VrTrackedHandSample(
              headRelativeMeters: fusedLeft,
              pinchTipHeadRelativeMeters: leftPinchTip,
              palmDepthMeters: (-fusedLeft.z).abs(),
              confidence: leftConf,
              raised: fusedLeft.y > -0.22,
              pinchStrength: _visorLeftPinch,
              activePinchFinger: _visorLeftActiveFinger,
              fingerPinchStrengths: _visorLeftFingerStrengths,
              landmarks21Normalized: _visorLeftLandmarks21,
            ),
      right: fusedRight == null
          ? null
          : VrTrackedHandSample(
              headRelativeMeters: fusedRight,
              pinchTipHeadRelativeMeters: rightPinchTip,
              palmDepthMeters: (-fusedRight.z).abs(),
              confidence: rightConf,
              raised: fusedRight.y > -0.22,
              pinchStrength: effectiveRightPinch,
              activePinchFinger: _visorRightActiveFinger,
              fingerPinchStrengths: _visorRightFingerStrengths,
              landmarks21Normalized: _visorRightLandmarks21,
            ),
      timestampMicros: nowMicros,
      sourceLabel: effectiveSourceLabel,
    );
  }

  void reset() {
    _leftFilter.reset();
    _rightFilter.reset();
    _leftPinchTipFilter.reset();
    _rightPinchTipFilter.reset();
    _visorLeftRaw = null;
    _visorRightRaw = null;
    _visorLeftPinchTipRaw = null;
    _visorRightPinchTipRaw = null;
    _hasLeftDepth = false;
    _hasRightDepth = false;
    _visorLeftDepthMeters = 0.52;
    _visorRightDepthMeters = 0.52;
    _joystickHandRaw = null;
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
    _joystickHandConf = 0.0;
    _lastMediaPipeHandsUs = -1;
    _lastVisorUs = -1;
    _lastJoystickUs = -1;
    _latestComparison = null;
  }
}

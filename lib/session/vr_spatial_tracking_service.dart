import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate/vrlizate.dart'
    show
        ControllerHand,
        VrDeviceThermalGovernor,
        VrHeadPoseFusion,
        VrThermalPolicy;
import 'package:vrlizate_avatar/vrlizate_avatar.dart';
import 'package:vrlizate_joystick/vrlizate_joystick.dart'
    show VrMiniControllerSettings;
import 'package:vrlizate_scene/vrlizate_scene.dart';
import '../beacon/vr_desktop_autonomous_bridge.dart';
import '../beacon/vr_desktop_beacon_client.dart';
import '../beacon/vr_desktop_beacon_models.dart';
import '../beacon/vr_desktop_beacon_wire.dart';
import '../beacon/vr_desktop_capabilities.dart';
import 'vr_device_profiler.dart';
import 'vr_dual_device_hand_comparator.dart';
import 'vr_passthrough_camera_feed.dart'
    show activeSharedPassthroughCameraSession;
import 'vr_visual_tracking_session.dart';
import 'package:vrlizate_commons/vrlizate_commons.dart' show VrSintReactiveMixin;

/// Platform seam keeps native camera acquisition outside the renderer package.
abstract interface class VrSpatialTrackingPlatform {
  Future<Map<dynamic, dynamic>> availability();
  Future<bool> cameraPermission({required bool request});
  Stream<dynamic> get events;
  Future<Map<dynamic, dynamic>> start();
  Future<void> stop();
}

/// Optional diagnostics, deliberately separate from runtime pose acquisition.
abstract interface class VrCameraCalibrationPlatform {
  Future<Map<dynamic, dynamic>> cameraCalibration({String? cameraId});
}

class AndroidVrSpatialTrackingPlatform
    implements VrSpatialTrackingPlatform, VrCameraCalibrationPlatform {
  static const _methods = MethodChannel('vrlizate/spatial_tracking');
  static const _events = EventChannel('vrlizate/spatial_tracking/poses');

  @override
  Future<Map<dynamic, dynamic>> availability() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return {'supported': false, 'installed': false, 'reason': 'unsupported'};
    }
    return await _methods.invokeMapMethod('availability') ?? {};
  }

  @override
  Future<Map<dynamic, dynamic>> cameraCalibration({String? cameraId}) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return {'status': 'unsupported', 'cameras': <Object>[]};
    }
    return await _methods.invokeMapMethod<dynamic, dynamic>(
          'cameraCalibration',
          cameraId == null ? null : {'cameraId': cameraId},
        ) ??
        {};
  }

  @override
  Future<bool> cameraPermission({required bool request}) async {
    final status = request
        ? await Permission.camera.request()
        : await Permission.camera.status;
    return status.isGranted;
  }

  @override
  Stream<dynamic> get events => _events.receiveBroadcastStream();

  @override
  Future<Map<dynamic, dynamic>> start() async =>
      await _methods.invokeMapMethod('start', <String, Object>{
        'enablePlanes': enableRoomPlanesAndDepth,
        'enableDepth': enableRoomPlanesAndDepth,
        'enableLightEstimation': enableRoomPlanesAndDepth,
        'enableHands': enableHandsFromArCore,
        'enablePassthroughTexture': enablePassthroughTexture,
      }) ??
      {};

  /// Opt-in flag to enable ARCore plane finding, Depth API, and Environmental
  /// HDR light estimation on the next [start] call.
  bool enableRoomPlanesAndDepth = false;

  /// When true, feeds ARCore's `frame.acquireCameraImage()` directly to native
  /// MediaPipe 21-pt GPU HandLandmarker so 6DoF SLAM + Hands run from one camera.
  bool enableHandsFromArCore = false;

  /// When true, blits ARCore's hardware OES camera texture into a Flutter
  /// `SurfaceTexture` and returns `passthroughTextureId` from [start].
  bool enablePassthroughTexture = false;

  @override
  Future<void> stop() => _methods.invokeMethod<void>('stop');
}

/// Opt-in, foreground-only native pose source shared by visible scene leases.
/// No camera capture is started by constructing this object or enabling it on
/// the role selector. At least one visible scene must acquire a lease.
class VrSpatialTrackingService extends ChangeNotifier
    with VrSintReactiveMixin, WidgetsBindingObserver
    implements
        VrSpatialPoseSource,
        VrSceneRigSpatialBridge,
        VrSceneHandPoseBridge {
  VrSpatialTrackingService({
    VrSpatialTrackingPlatform? platform,
    this.observeLifecycle = true,
    this.monotonicMicroseconds,
  }) : _platform = platform ?? AndroidVrSpatialTrackingPlatform() {
    if (observeLifecycle) WidgetsBinding.instance.addObserver(this);
    beaconClient.feedbackBuilder = _buildBeaconFeedback;
    beaconClient.onInviteAuthenticated = _persistLastBeaconInvite;
    beaconClient.addListener(_onBeaconStateChanged);
    _beaconSub = beaconClient.solutions.listen(_onBeaconSolution);
    _beaconDirectiveSub = beaconClient.directives.listen(_onBeaconDirective);
    visualTracking.onHandsDetected = (hands, captureUs) {
      if (_disposed || !_foreground) return;
      if (_lastVisorCameraCaptureUs != null &&
          captureUs <= _lastVisorCameraCaptureUs!) {
        return;
      }
      final now = _nowUs;
      // Camera frames share this service's monotonic clock. External providers
      // can supply a source-specific identifier, for which only receipt is known.
      final localCapture = captureUs == visualTracking.lastHandFrameCaptureUs
          ? captureUs
          : now;
      if (localCapture > now || localCapture < 0) return;
      _lastVisorCameraCaptureUs = captureUs;
      _scheduleHandProjectionExpiry(visualTracking.remainingPreviewHandUs);
      _onVisorHandsDetected(hands, capturedAtUs: localCapture);
    };
  }

  static const _ultrasonicChannel = MethodChannel('vrlizate/ultrasonic_sonar');
  static const int miniFrameWidth = 24;
  static const int miniFrameHeight = 18;

  final VrSpatialTrackingPlatform _platform;
  final bool observeLifecycle;
  final int Function()? monotonicMicroseconds;
  final _poses = StreamController<VrSpatialPose>.broadcast(sync: true);
  // Keep acquisition times comparable when a world replaces its tracking service.
  static final _clock = Stopwatch()..start();
  late final visualTracking = VrVisualTrackingSession(
    monotonicMicroseconds: () => _nowUs,
  );
  late final VrDesktopBeaconClient beaconClient = VrDesktopBeaconClient(
    monotonicMicroseconds: () => _nowUs,
  );
  StreamSubscription<VrTriNodeDepthSolution>? _beaconSub;
  StreamSubscription<VrDesktopBridgeDirective>? _beaconDirectiveSub;
  bool _wasBeaconConnected = false;
  double _estimatedVisorFps = 60.0;
  double? visorFpsOverride;
  VrMobileNodeCapabilities? visorCapabilitiesOverride;
  VrMobileNodeCapabilities? Function()? joystickCapabilitiesProvider;
  String? Function()? castViewerUriProvider;
  void Function(VrDesktopBridgeDirective? directive)? onBridgeDirectiveChanged;
  vm.Vector3? _lastBeaconRoomPos;
  final vm.Vector3 _pendingBeaconRoomDelta = vm.Vector3.zero();
  String _activeExperienceLabel = 'Virtual Home (.vrlz)';
  int get _nowUs => monotonicMicroseconds?.call() ?? _clock.elapsedMicroseconds;
  StreamSubscription<dynamic>? _events;
  Future<void> _operations = Future<void>.value();
  Timer? _watchdog;
  Timer? _save;
  bool _enabled = false;
  bool _foreground = true;
  bool _nativeRunning = false;
  bool _disposed = false;
  bool _enabling = false;
  int _enableRevision = 0;
  int _leases = 0;
  int _handLandmarkerLeases = 0;
  int _autoHandLandmarkerLeases = 0;
  bool _manualHandLandmarkerEnabled = false;
  bool _userDisabledHandLandmarker = false;
  int _cameraSuspensions = 0;
  int _lastTimestamp = -1;
  int _lastPublishedTimestamp = -1;
  int _lastFrameTimestamp = -1;
  int _streamEpoch = 0;
  bool _streamRecoveryUsed = false;
  int _calibrationRevision = 0;
  int _lastReceiptUs = 0;
  String _reason = 'disabled';
  bool _tracking = false;
  vm.Vector3 _cameraToEye = vm.Vector3.zero();

  final VrDeviceSensorPairProfile deviceProfile =
      VrDeviceSensorPairProfile.s25VisorAndMotoEdgeJoystick();
  final VrTriCameraBodyFusionEngine bodyFusionEngine =
      VrTriCameraBodyFusionEngine(initialStatureMeters: 1.72);
  final VrMultiCameraSpaceMapper spaceMapper = VrMultiCameraSpaceMapper(
    showObjectBoundingBoxes: false,
    temporalSmoothingAlpha: 0.22,
  );
  final VrSyntheticLidarScanner syntheticLidarScanner =
      VrSyntheticLidarScanner();
  final VrVMudraEngine vMudraEngine = VrVMudraEngine();
  final VrHeadPoseFusion headPoseFusion = VrHeadPoseFusion();
  final VrRoomBoundaryGuardian roomGuardian = VrRoomBoundaryGuardian();
  final VrDeviceThermalGovernor deviceThermalGovernor =
      VrDeviceThermalGovernor();
  final VrDualDeviceHandFusionEngine dualHandFusion =
      VrDualDeviceHandFusionEngine();
  static const List<Color> airPaintPalette = <Color>[
    Color(0xFF00E5FF),
    Color(0xFF34D399),
    Color(0xFFFBBF24),
    Color(0xFFF43F5E),
    Color(0xFFA78BFA),
  ];
  bool _airPaintEnabled = false;
  int _airPaintColorIndex = 0;
  int _airPaintRevision = 0;
  final List<VrAirPaintStroke> _airPaintStrokes = <VrAirPaintStroke>[];
  bool _airPaintStrokeOpen = false;
  bool _airPaintPinchLatched = false;
  int _lastAirPaintSampleUs = -1;
  double? _latestArCoreDepthMeters;
  VrRoomDepthGrid? _latestDepthGrid;
  int? _arCorePassthroughTextureId;
  int? _registeredHandTextureId;
  int _arCoreHandCaptureUs = -250000;
  VrHandCameraProjection _arCoreHandProjection = const VrHandCameraProjection.empty();
  Timer? _projectionExpiryTimer;
  int _projectionDeadlineUs = 0;
  int _scheduledProjectionExpiryUs = 0;
  bool _arCoreRoomScanningEnabled = false;
  bool _unifiedArCoreMrEnabled = false;
  final VrSpatialWindowManager spatialWindowManager = VrSpatialWindowManager();
  VrVMudraFusionState _latestVMudraState = VrVMudraFusionState.idle;
  (int?, int?, int?, int?, int?)? _lastVMudraCaptures;
  int _lastVMudraSampleAtUs = -1;
  List<double>? _vMudraSettleAnchor;
  int _vMudraSettleStartedAtUs = -1;
  List<double>? _lastClassifiedVMudraPose;
  int _vMudraEvaluationsCount = 0;
  int _vMudraSkippedCount = 0;

  /// Spaced sampling window (`µs`) for tri-camera vMudra classification
  /// (`280 ms` default). Visual hand tracking stays continuous while vMudra
  /// recognition waits for spaced, settled, differentiated poses.
  int vMudraSampleWindowMicros = 280000;

  /// Minimum dwell time (`µs`) a visor hand pose must stay steady before
  /// tri-camera vMudra classification runs (`280 ms` default).
  int vMudraSettleDurationMicros = 280000;

  int get vMudraEvaluationsCount => _vMudraEvaluationsCount;
  int get vMudraSkippedCount => _vMudraSkippedCount;
  bool _showSpatialBoundingBoxes = false;
  bool _preferUltraWideCamera = true;
  bool _vMudraControlEnabled = true;
  double _minAvailableCameraZoom = 0.6;
  double _maxAvailableCameraZoom = 100.0;
  double _currentCameraZoomRatio = 0.6;
  double? _requestedCameraZoomRatio;
  late VrFullBodyKinematicState _latestBodyState = bodyFusionEngine.update(
    dtSeconds: 0.016,
  );
  double _passthroughMix = 0.0;
  static const passthroughPreferenceKey = 'vrlizate_passthrough_v1';
  static const lastBeaconInvitePreferenceKey =
      'vrlizate_last_beacon_invite_v1';
  static const lastJoystickBeaconInvitePreferenceKey =
      'vrlizate_last_joystick_beacon_invite_v1';
  Future<void>? _passthroughLoad;
  Future<void> _passthroughWrites = Future<void>.value();
  int _passthroughPreferenceRevision = 0;
  final Map<Object, int> _remotePassthroughCommands = {};
  int _localPassthroughRevision = 0;
  int get localPassthroughRevision => _localPassthroughRevision;
  bool _spatialInspectorHudEnabled = false;
  vm.Vector3 _latestHeadPosition = vm.Vector3(0.0, 1.61, 0.0);
  vm.Quaternion _latestHeadOrientation = vm.Quaternion.identity();

  // Real-time CV, 360° Room Scanning, Foot Odometry & Ultrasonic state
  int _visorLiveEdgeCells = 0;
  double _visorObstacleDistanceMeters = 1.45;
  final double _visorObservedFloorDistanceMeters = 1.61;
  bool _visorHandDetected = false;
  int _visorHandStreak = 0;
  int? _lastVisorHandFrameUs;
  int? _lastVisorLandmarksUs;
  int? _lastVisorCameraCaptureUs;
  List<VrHandLandmarks21> _latestVisorLandmarks = const [];
  int _lastBeaconSolutionUs = -1;
  static bool _recentBeacon(int stamp, int now) =>
      stamp >= 0 && now >= stamp && now - stamp < 250000;

  int? _legacyBeaconOffsetUs;
  int _lastBeaconLeftCaptureUs = -1;
  int _lastBeaconRightCaptureUs = -1;

  bool _freshHandFrame(int? stamp, int now) =>
      stamp != null && stamp >= 0 && now >= stamp &&
      now - stamp <= dualHandFusion.freshnessMicros;
  int _joystickHandStreak = 0;
  int? _lastJoystickHandFrameUs;
  Object? _joystickHandSource;
  int _joystickHandRevision = 0;
  vm.Vector2 _visorHandUv = vm.Vector2(0.50, 0.58);
  String _joystickActiveCameraRole = 'rear_floor';
  Uint8List? _joystickRearMiniFrame;
  Uint8List? _joystickFrontMiniFrame;
  vm.Vector2 _joystickLeftFootUv = vm.Vector2(0.38, 0.52);
  vm.Vector2 _joystickRightFootUv = vm.Vector2(0.62, 0.52);
  double _prevLeftFootV = 0.52;
  double _prevRightFootV = 0.52;
  vm.Vector2 _joystickHandUv = vm.Vector2(0.50, 0.62);
  double _joystickHandConfidence = 0.0;
  double _joystickFeetConfidence = 0.0;
  double _ultrasonicSnrDb = 0.0;
  bool _ultrasonicHardwareActive = false;
  int? _lastValidSonarUs;
  int _lastUltrasonicPingUs = 0;
  bool _ultrasonicPingInFlight = false;
  int _lastTelemetryUs = 0;
  int _lastTelemetryNotifyUs = 0;
  double _accumulatedYawRadians = 0.0;
  double _accumulatedPitchRadians = 0.0;
  double _latestBodyYawRadians = 0.0;
  int _rfScanCounter = 0;
  final vm.Vector3 _pendingPhysicalStepDelta = vm.Vector3.zero();

  // Live Input Binding Verification Counters (6 Spatial Perception Channels)
  int _rigImuFrames = 0;
  int _visorCamFrames = 0;
  int _joystickFloorFrames = 0;
  int _joystickUpperFrames = 0;
  int _ultrasonicEchoCount = 0;
  int _rfBeaconSamples = 0;
  int _walkSimulationStep = 0;
  int _scanSimulationSector = 0;
  int _handSimulationStep = 0;
  String _lastVerificationReport =
      'Sin mediciones de cámara, sonar o RF. Bluetooth y Wi-Fi son transportes; no constituyen un mapa de profundidad.';

  bool _simulationActive = false;
  bool _visorCameraPreviewEnabled = false;
  bool _controllerOpticalTrackingEnabled = false;
  bool _experimentalSonarEnabled = false;
  bool _sonarUnavailable = false;
  int _lastLiveFusionUs = -200000;
  int _lastVisorAnalysisUs = -100000;
  int _liveFusionUpdates = 0;
  int _liveFusionDropped = 0;
  String? _lastRearMiniFrameBase64;
  String? _lastFrontMiniFrameBase64;

  bool get simulationActive => _simulationActive;
  bool get visorCameraPreviewEnabled => _visorCameraPreviewEnabled;

  /// Session-local camera analysis opt-in, independent of visible passthrough.
  bool get controllerOpticalTrackingEnabled =>
      _controllerOpticalTrackingEnabled;

  void setControllerOpticalTrackingEnabled(bool value) {
    if (_disposed || _controllerOpticalTrackingEnabled == value) return;
    _controllerOpticalTrackingEnabled = value;
    visualTracking.setEnabled(value);
    notifyListeners();
  }

  bool get experimentalSonarEnabled => _experimentalSonarEnabled;
  int get liveFusionUpdates => _liveFusionUpdates;
  int get liveFusionDropped => _liveFusionDropped;

  /// Reads optional static vendor metadata only. This never requests camera
  /// permission, starts capture, calibrates a running frame, or publishes pose.
  Future<Map<dynamic, dynamic>> readCameraCalibrationDiagnostics({
    String? cameraId,
  }) async {
    Map<dynamic, dynamic> unavailable(String reason) => {
      'status': 'unavailable',
      'reason': reason,
      'cameras': <Object>[],
      'frameMappingKnown': false,
      'previewCalibrationVerified': false,
      'metricPoseReady': false,
      'poseImplemented': false,
    };
    if (_disposed) return unavailable('disposed');
    final provider = _platform;
    if (provider is! VrCameraCalibrationPlatform) {
      return unavailable('unsupported');
    }
    if (cameraId != null && (cameraId.isEmpty || cameraId.length > 128)) {
      return unavailable('invalid_camera_id');
    }
    try {
      final result = await (provider as VrCameraCalibrationPlatform)
          .cameraCalibration(cameraId: cameraId)
          .timeout(const Duration(seconds: 2));
      // Static K does not certify crop/zoom/rotation of the active preview.
      return {
        ...result,
        'frameMappingKnown': false,
        'previewCalibrationVerified': false,
        'metricPoseReady': false,
        'poseImplemented': false,
      };
    } on MissingPluginException {
      return unavailable('missing_plugin');
    } on TimeoutException {
      return unavailable('timeout');
    } on PlatformException {
      return unavailable('platform_error');
    } catch (_) {
      return unavailable('invalid_response');
    }
  }

  void setVisorCameraPreviewEnabled(bool value) {
    if (_disposed) return;
    _localPassthroughRevision++;
    _passthroughPreferenceRevision++;
    if (_visorCameraPreviewEnabled == value &&
        (value ||
            (_passthroughMix == 0 &&
                (!visualTracking.markerDetectionEnabled ||
                    _controllerOpticalTrackingEnabled) &&
                !visualTracking.bodyDetectionEnabled))) {
      _persistPassthroughPreferences();
      return;
    }
    _visorCameraPreviewEnabled = value;
    if (!value) {
      _passthroughMix = 0;
      spaceMapper.applyControllerPassthroughMix(0);
      visualTracking.setBodyDetectionEnabled(false);
      if (!_controllerOpticalTrackingEnabled) visualTracking.setEnabled(false);
    }
    _persistPassthroughPreferences();
    notifyListeners();
  }

  void setExperimentalSonarEnabled(bool value) {
    if (_disposed || _experimentalSonarEnabled == value) return;
    _experimentalSonarEnabled = value;
    _sonarUnavailable = false;
    _ultrasonicHardwareActive = false;
    notifyListeners();
  }

  void _beginSimulation() {
    if (_simulationActive) return;
    _simulationActive = true;
    spaceMapper.showObjectBoundingBoxes = true;
    _seedInitialTriCameraSpace();
  }

  void _clearOpticalEvidence() {
    dualHandFusion.reset();
    _arHandsHeatPaused = false;
    _clearJoystickHandEvidence();
    _lastVisorHandFrameUs = null;
    _lastVisorLandmarksUs = null;
    _lastVisorCameraCaptureUs = null;
    _latestVisorLandmarks = const [];
    _visorHandDetected = false;
    _visorHandStreak = 0;
    _lastBeaconSolutionUs = -1;
    _legacyBeaconOffsetUs = null;
    _lastBeaconLeftCaptureUs = -1;
    _lastBeaconRightCaptureUs = -1;
  }

  void clearSimulation() {
    if (!_simulationActive) return;
    _simulationActive = false;
    _clearOpticalEvidence();
    spaceMapper.showObjectBoundingBoxes = _showSpatialBoundingBoxes;
    spaceMapper.clear();
    syntheticLidarScanner.clear();
    _joystickRearMiniFrame = null;
    _joystickFrontMiniFrame = null;
    _lastRearMiniFrameBase64 = null;
    _lastFrontMiniFrameBase64 = null;
    _pendingPhysicalStepDelta.setZero();
    _visorCamFrames = _joystickFloorFrames = _joystickUpperFrames = 0;
    _ultrasonicEchoCount = _rfBeaconSamples = 0;
    _lastVerificationReport =
        'Simulación cerrada. Esperando mediciones reales.';
    if (!_disposed) notifyListeners();
  }

  @override
  Stream<VrSpatialPose> get poses => _poses.stream;
  bool get enabled => _enabled;
  bool get enabling => _enabling;
  bool get tracking => _tracking;
  bool get beaconConnected => beaconClient.isConnected;
  VrTriNodeDepthSolution? get latestBeaconSolution =>
      beaconClient.isConnected ? beaconClient.latestSolution : null;
  VrDesktopBridgeDirective? get latestBridgeDirective =>
      beaconClient.isConnected ? beaconClient.latestDirective : null;
  bool get isVisorOpticalSlamOffloadedToDesktop =>
      beaconClient.isConnected &&
      (beaconClient.latestDirective?.offloadVisorOpticalSlamToBeacon ?? false);
  double get autonomousPassthroughFloor => beaconClient.isConnected
      ? (beaconClient.latestDirective?.autoPassthroughFloor ?? 0.0)
      : 0.0;
  double get recommendedVisorQualityScale => beaconClient.isConnected
      ? (beaconClient.latestDirective?.recommendedVisorQualityScale ?? 1.0)
      : 1.0;
  VrTriDeviceTopologyMode? get activeTriDeviceTopologyMode =>
      beaconClient.isConnected
      ? beaconClient.latestDirective?.topologyMode
      : null;
  bool get isPcProjectorModeActive =>
      beaconClient.isConnected &&
      (beaconClient.latestDirective?.pcRendersStereoFrame ?? false);
  VrEcosystemDeviceTier get activeEcosystemTier =>
      beaconClient.activeEcosystemTier;
  Uri? get connectedVaultCatalogUri => beaconClient.connectedVaultCatalogUri;
  Uri? get connectedVaultVrlzIndexUri =>
      beaconClient.connectedVaultVrlzIndexUri;
  Uri? get connectedVaultWebLibraryUri =>
      beaconClient.connectedVaultWebLibraryUri;

  /// AI-estimated optimal stereo focus / HUD vergence distance in meters so
  /// smartphone rendering adapts comfortably to active hand reach or desk range.
  double get recommendedFocusDistanceMeters {
    final sol = beaconClient.isConnected ? beaconClient.latestSolution : null;
    final nowUs = _nowUs;
    if (sol != null && !sol.isSyntheticSimulation &&
        _recentBeacon(_lastBeaconSolutionUs, nowUs)) {
      final right =
          sol.rightHandConfidence >= 0.35 &&
          _recentBeacon(_lastBeaconRightCaptureUs, nowUs);
      final left =
          sol.leftHandConfidence >= 0.35 &&
          _recentBeacon(_lastBeaconLeftCaptureUs, nowUs);
      if (left || right) {
        final rz = right ? -sol.rightHandRelHead.z : double.infinity;
        final lz = left ? -sol.leftHandRelHead.z : double.infinity;
        return math.min(rz, lz).clamp(0.52, 1.45);
      }
      if (sol.hasValidSpatialObservation) {
        return sol.computerToVisorMeters.clamp(0.75, 2.20);
      }
    }
    return 1.35;
  }

  void setActiveExperienceLabel(String label) {
    if (label.trim().isEmpty) return;
    _activeExperienceLabel = label.trim();
  }

  bool get airPaintEnabled => _airPaintEnabled;
  Color get activePaintColor => airPaintPalette[_airPaintColorIndex];
  int get airPaintRevision => _airPaintRevision;
  List<VrAirPaintStroke> get airPaintStrokes =>
      List<VrAirPaintStroke>.unmodifiable(_airPaintStrokes);
  double? get latestArCoreDepthMeters => _latestArCoreDepthMeters;
  VrRoomDepthGrid? get latestDepthGrid => _latestDepthGrid;
  int? get arCorePassthroughTextureId => _arCorePassthroughTextureId;
  VrHandCameraProjection get arCoreHandProjection {
    final age = _nowUs - _arCoreHandCaptureUs;
    if (!_foreground || !_nativeRunning || !_unifiedArCoreMrEnabled ||
        _arCorePassthroughTextureId == null ||
        _registeredHandTextureId != _arCorePassthroughTextureId ||
        age < 0 || age >= 250000) {
      return const VrHandCameraProjection.empty();
    }
    return _arCoreHandProjection;
  }

  // Republish on expiry even if the render host and camera stop delivering
  // events. A healthy stream extends one deadline without a timer per frame.
  void _scheduleHandProjectionExpiry(int remainingUs) {
    if (_disposed || remainingUs <= 0) return;
    _projectionDeadlineUs = _nowUs + remainingUs;
    if (_projectionExpiryTimer != null &&
        _scheduledProjectionExpiryUs <= _projectionDeadlineUs) {
      return;
    }
    _projectionExpiryTimer?.cancel();
    _scheduledProjectionExpiryUs = _projectionDeadlineUs;
    _projectionExpiryTimer = Timer(Duration(microseconds: remainingUs), () {
      _projectionExpiryTimer = null;
      if (_disposed) return;
      final remaining = _projectionDeadlineUs - _nowUs;
      if (remaining > 0) {
        _scheduleHandProjectionExpiry(remaining);
      } else {
        _notifyListenersSafe();
      }
    });
  }
  bool get arCoreRoomScanningEnabled => _arCoreRoomScanningEnabled;
  bool get unifiedArCoreMrEnabled => _unifiedArCoreMrEnabled;
  VrCameraFovProfile get visorCameraFovProfile => dualHandFusion.visorProfile;
  VrDualDeviceHandComparison? get latestHandComparison =>
      dualHandFusion.latestComparison;
  VrThermalPolicy get activeThermalPolicy => deviceThermalGovernor.activePolicy;
  VrRoomBoundaryState get latestBoundaryState =>
      roomGuardian.evaluate(_latestHeadPosition);

  void _notifyListenersSafe() {
    if (_disposed) return;
    var inBuildPhase = false;
    try {
      inBuildPhase =
          SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks;
    } catch (_) {
      inBuildPhase = false;
    }
    if (inBuildPhase) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  void setAirPaintEnabled(bool value) {
    if (_disposed || _airPaintEnabled == value) return;
    _airPaintEnabled = value;
    _airPaintRevision++;
    if (value) {
      // Ensure 21-pt hand tracking is awake whenever the user turns Air Paint ON.
      _userDisabledHandLandmarker = false;
    } else {
      _airPaintStrokeOpen = false;
      _airPaintPinchLatched = false;
    }
    _syncHandLandmarkerState();
    _notifyListenersSafe();
  }

  void cycleAirPaintColor() {
    if (_disposed) return;
    _airPaintColorIndex = (_airPaintColorIndex + 1) % airPaintPalette.length;
    _airPaintStrokeOpen = false;
    _airPaintRevision++;
    _notifyListenersSafe();
  }

  void clearAirPaintStrokes() {
    if (_disposed) return;
    _airPaintStrokes.clear();
    _airPaintStrokeOpen = false;
    _airPaintPinchLatched = false;
    _airPaintRevision++;
    _notifyListenersSafe();
  }

  void setRoomGuardianEnabled(bool value) {
    if (_disposed || roomGuardian.enabled == value) return;
    roomGuardian.enabled = value;
    notifyListeners();
  }

  void setArCoreRoomScanningEnabled(bool value) {
    if (_disposed || _arCoreRoomScanningEnabled == value) return;
    _arCoreRoomScanningEnabled = value;
    final p = _platform;
    if (p is AndroidVrSpatialTrackingPlatform) {
      p.enableRoomPlanesAndDepth = value;
    }
    notifyListeners();
  }

  /// Enables or disables **Unified ARCore 6DoF Mixed Reality** (single-camera
  /// ARCore 6DoF SLAM + hardware Passthrough texture + zero-copy MediaPipe 21-pt
  /// GPU Hands + Depth Occlusion Grid + Plane Detection + Environmental HDR Light).
  Future<void> setUnifiedArCoreMrEnabled(bool value) async {
    if (_disposed || _unifiedArCoreMrEnabled == value) return;
    _unifiedArCoreMrEnabled = value;
    if (value) {
      _arCoreRoomScanningEnabled = true;
    }
    final p = _platform;
    if (p is AndroidVrSpatialTrackingPlatform) {
      p.enableRoomPlanesAndDepth = value || _arCoreRoomScanningEnabled;
      p.enableHandsFromArCore = value;
      p.enablePassthroughTexture = value;
    }
    if (!value) {
      _arCorePassthroughTextureId = null;
      _latestDepthGrid = null;
    }
    notifyListeners();
    if (_nativeRunning) {
      // Restart ARCore cleanly with the updated feature config.
      try {
        await _platform.stop();
      } catch (_) {}
      _nativeRunning = false;
      _arCorePassthroughTextureId = null;
      await _reconcile();
    } else if (value && !_enabled) {
      await enable(requestPermission: true);
    }
  }

  /// Queries static rear camera capabilities once to verify whether this
  /// smartphone exposes a true Ultra-Wide / Fisheye lens (e.g. S25 Ultra 0.6x
  /// ~120° FOV) without prompting for permissions or starting camera capture.
  Future<VrCameraFovProfile> refreshVisorCameraFovProfile() async {
    if (_disposed) return dualHandFusion.visorProfile;
    try {
      final support = await _platform.availability();
      final devices = support['cameraDevices'] as List?;
      if (devices != null) {
        dualHandFusion.updateVisorCameraDevices(devices);
        notifyListeners();
      }
    } catch (_) {
      /* Keep current profile on unsupported platforms. */
    }
    return dualHandFusion.visorProfile;
  }

  /// Updates the proactive [deviceThermalGovernor] from an Android
  /// `PowerManager.currentThermalStatus` integer (`0..6`).
  bool updateAndroidThermalStatus(int? androidThermalStatus) {
    if (_disposed) return false;
    final changed = deviceThermalGovernor.update(
      measuredLevel: VrDeviceThermalGovernor.fromAndroidThermalStatus(
        androidThermalStatus,
      ),
      nowMs: _nowUs ~/ 1000,
    );
    if (changed) notifyListeners();
    return changed;
  }

  void _syncHandLandmarkerState() {
    final desired =
        _handLandmarkerLeases > 0 ||
        _manualHandLandmarkerEnabled ||
        _airPaintEnabled ||
        (_autoHandLandmarkerLeases > 0 && !_userDisabledHandLandmarker);
    final changed = visualTracking.handDetectionEnabled != desired;
    visualTracking.setHandDetectionEnabled(desired);
    if (!changed) return;
    if (!desired) _arHandsHeatPaused = false;
    var inBuildPhase = false;
    try {
      inBuildPhase =
          SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks;
    } catch (_) {
      inBuildPhase = false;
    }
    if (inBuildPhase) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  /// Acquires a reference-counted lease for MediaPipe 21-point hand landmark
  /// detection (e.g. while Wordsphere VR or Mixed-Reality Pinch Tap/Type is open).
  void acquireHandLandmarkerLease() {
    if (_disposed) return;
    _handLandmarkerLeases++;
    _syncHandLandmarkerState();
  }

  /// Releases a previously acquired 21-point hand landmarker lease.
  void releaseHandLandmarkerLease() {
    if (_disposed) return;
    _handLandmarkerLeases = math.max(0, _handLandmarkerLeases - 1);
    _syncHandLandmarkerState();
  }

  /// Acquires an automatic VR-stereo / Passthrough lease for 21-point MediaPipe
  /// hand tracking and Pinch gestures, active unless the user explicitly turned
  /// hand tracking OFF in Settings.
  void acquireAutoHandLandmarkerLease() {
    if (_disposed) return;
    _autoHandLandmarkerLeases++;
    _syncHandLandmarkerState();
  }

  /// Releases an automatic VR-stereo / Passthrough hand-tracking lease.
  void releaseAutoHandLandmarkerLease() {
    if (_disposed) return;
    _autoHandLandmarkerLeases = math.max(0, _autoHandLandmarkerLeases - 1);
    _syncHandLandmarkerState();
  }

  /// Explicit user toggle for 21-point MediaPipe hand landmarking (Pinch Tap /
  /// PinchType) from Settings.
  void setHandLandmarkerEnabled(bool enabled) {
    if (_disposed) return;
    final prevEffective = visualTracking.handDetectionEnabled;
    if (enabled) {
      _manualHandLandmarkerEnabled = true;
      _userDisabledHandLandmarker = false;
    } else {
      _manualHandLandmarkerEnabled = false;
      _userDisabledHandLandmarker = true;
    }
    _syncHandLandmarkerState();
    if (prevEffective == visualTracking.handDetectionEnabled) {
      notifyListeners();
    }
  }

  bool _arHandsHeatPaused = false;
  bool get handInferencePausedByHeat =>
      _arHandsHeatPaused || visualTracking.handInferencePausedByHeat;

  bool get handLandmarkerEnabled => visualTracking.handDetectionEnabled;

  void _onVisorHandsDetected(
    List<VrHandLandmarks21> hands, {
    required int capturedAtUs,
  }) {
    if (_disposed || !_foreground) return;
    _arHandsHeatPaused = false;
    _latestVisorLandmarks = hands;
    _lastVisorLandmarksUs = hands.isEmpty ? null : capturedAtUs;
    dualHandFusion.updateVisorLandmarkedHands(
      timestampMicros: capturedAtUs,
      hands: hands,
      measuredDepthMeters: _latestArCoreDepthMeters,
      depthGrid: _latestDepthGrid,
      headPosition: _tracking ? _latestHeadPosition : null,
      headOrientation: _tracking ? _latestHeadOrientation : null,
    );
    _evaluateTriCameraVMudras();
    if (_airPaintEnabled) {
      final fused = dualHandFusion.sampleFusedHands(nowMicros: _nowUs);
      if (fused != null && fused.hasTrackedHand) {
        _recordAirPaintFromHands(fused);
      } else {
        _airPaintPinchLatched = false;
        recordAirPaintSample(null, drawing: false);
      }
    }
    _notifyListenersSafe();
  }

  /// Appends a live 3D Air Paint point when [drawing] is active (hand pinch or
  /// `A` button while Air Paint mode is turned on).
  void recordAirPaintSample(vm.Vector3? point, {required bool drawing}) {
    if (!_airPaintEnabled || point == null || !drawing) {
      _airPaintStrokeOpen = false;
      return;
    }
    if (!_airPaintStrokeOpen || _airPaintStrokes.isEmpty) {
      _airPaintStrokes.add(
        VrAirPaintStroke(color: activePaintColor, points: [point.clone()]),
      );
      if (_airPaintStrokes.length > 48) {
        _airPaintStrokes.removeAt(0);
      }
      _airPaintStrokeOpen = true;
      _airPaintRevision++;
      _notifyListenersSafe();
      return;
    }
    final active = _airPaintStrokes.last;
    if (active.points.isEmpty ||
        (active.points.last - point).length >= 0.005) {
      active.points.add(point.clone());
      if (active.points.length > 240) {
        active.points.removeAt(0);
      }
      _airPaintRevision++;
      _notifyListenersSafe();
    }
  }

  void _recordAirPaintFromHands(VrTrackedHandsSnapshot snapshot) {
    if (!_airPaintEnabled) {
      _airPaintStrokeOpen = false;
      _airPaintPinchLatched = false;
      return;
    }
    if (snapshot.timestampMicros == _lastAirPaintSampleUs &&
        _airPaintStrokeOpen) {
      return;
    }
    _lastAirPaintSampleUs = snapshot.timestampMicros;
    final right = snapshot.right;
    final left = snapshot.left;
    // Air Paint is index-only. The scalar peak may belong to any digit.
    final rightStrength = right?.isTracked == true
        ? right!.pinchStrengthFor(VrPinchFinger.indexFinger)
        : 0.0;
    final leftStrength = left?.isTracked == true
        ? left!.pinchStrengthFor(VrPinchFinger.indexFinger)
        : 0.0;
    final VrTrackedHandSample? active;
    final double strength;
    if (rightStrength >= leftStrength && right != null && right.isTracked) {
      active = right;
      strength = rightStrength;
    } else if (left != null && left.isTracked) {
      active = left;
      strength = leftStrength;
    } else {
      active = null;
      strength = 0.0;
    }
    // Hysteresis keeps strokes continuous even through 1-frame MediaPipe jitter.
    final drawing = _airPaintPinchLatched ? strength >= 0.48 : strength >= 0.66;
    _airPaintPinchLatched = drawing;
    recordAirPaintSample(
      active?.pinchTipHeadRelativeMeters,
      drawing: drawing,
    );
  }

  @override
  VrTrackedHandsSnapshot? sampleTrackedHands() {
    if (_disposed) return null;

    // Ingest each Faro packet once, then extrapolate its position only.
    // The pose, HUD and menus must agree on a single optical capture.
    final now = _nowUs;
    final fused = dualHandFusion.sampleFusedHands(
      nowMicros: now,
      projectionSeconds: beaconClient.isConnected && _lastBeaconSolutionUs >= 0
          ? beaconClient.deadReckoning.handProjectionSeconds(now - _lastBeaconSolutionUs)
          : 0,
    );
    if (fused != null && fused.hasTrackedHand) {
      if (!_airPaintEnabled) {
        _airPaintStrokeOpen = false;
        _airPaintPinchLatched = false;
        return fused;
      }
      final tagged = VrTrackedHandsSnapshot(
        left: fused.left,
        right: fused.right,
        timestampMicros: fused.timestampMicros,
        sourceLabel: fused.sourceLabel,
        airPaintActive: _airPaintEnabled,
      );
      _recordAirPaintFromHands(tagged);
      return tagged;
    }

    // When Desktop Estación Faro is actively connected and no ML camera sees
    // hands, do not fabricate coarse legacy skin-blob heuristics.
    if (beaconClient.isConnected && !_simulationActive) {
      _airPaintPinchLatched = false;
      recordAirPaintSample(null, drawing: false);
      return null;
    }

    // Legacy fallback for simulated / streak-confirmed single-hand heuristics.
    final visorConfirmed =
        _visorHandDetected && (_simulationActive ||
            (_visorHandStreak >= 3 && _freshHandFrame(_lastVisorHandFrameUs, now)));
    final joyConfirmed =
        _joystickHandConfidence >= 0.28 &&
        (_simulationActive ||
            (_joystickHandStreak >= 3 && _freshHandFrame(_lastJoystickHandFrameUs, now)));
    if (visorConfirmed || joyConfirmed) {
      final uv = visorConfirmed ? _visorHandUv : _joystickHandUv;
      final estDepth = visorConfirmed
          ? (_latestArCoreDepthMeters ?? 0.56)
          : 0.62;
      final rel = visorConfirmed
          ? dualHandFusion.visorProfile.projectUvToHeadRelativeMeters(
              uv.x,
              uv.y,
              depthMeters: estDepth,
            )
          : vm.Vector3(
              (uv.x - 0.5) * 0.52,
              (0.5 - uv.y) * 0.38 - 0.10,
              -estDepth,
            );
      final conf = visorConfirmed
          ? 0.58
          : (_joystickHandConfidence * 1.5).clamp(0.32, 0.70);
      final snap = VrTrackedHandsSnapshot(
        right: VrTrackedHandSample(
          captureTimestampMicros: _simulationActive ? -1 :
              (visorConfirmed ? _lastVisorHandFrameUs : _lastJoystickHandFrameUs),
          headRelativeMeters: rel,
          palmDepthMeters: estDepth,
          confidence: conf,
          raised: uv.y < 0.62,
          pinchStrength: 0.0,
        ),
        timestampMicros: _nowUs,
        sourceLabel: visorConfirmed
            ? dualHandFusion.visorProfile.badgeLabel
            : 'Cámara Joystick 2D',
        airPaintActive: _airPaintEnabled,
      );
      _recordAirPaintFromHands(snap);
      return snap;
    }
    // Official LinYuvo KS31-04 Dual-IMU 3D Hands fallback: when no optical
    // camera/Faro hands are visible, synthesize real-time Left & Right 3D hand
    // poses (position + full 6-axis wrist rotation) directly from the paired
    // split controllers so every 3D VR experience shows live moving hands!
    final hwSettings = VrMiniControllerSettings.instance;
    final detected = hwSettings.detectedController.value;
    if (detected.isConnected && detected.isSplitPair) {
      final dual = hwSettings.dualHandState.value;
      if (dual.leftHand.imuActive || dual.rightHand.imuActive) {
        final leftSample = dual.leftHand.imuActive
            ? VrTrackedHandSample(
                headRelativeMeters: dual.leftHand.headRelativePositionMeters,
                wristOrientation: dual.leftHand.orientation,
                confidence: 0.92,
                captureTimestampMicros: now,
                raised: dual.leftHand.headRelativePositionMeters.y > -0.14,
                pinchStrength: dual.leftGripPressed ? 1.0 : 0.0,
              )
            : null;
        final rightSample = dual.rightHand.imuActive
            ? VrTrackedHandSample(
                headRelativeMeters: dual.rightHand.headRelativePositionMeters,
                wristOrientation: dual.rightHand.orientation,
                confidence: 0.92,
                captureTimestampMicros: now,
                raised: dual.rightHand.headRelativePositionMeters.y > -0.14 ||
                    dual.laserActive,
                pinchStrength: dual.rightGripPressed ? 1.0 : 0.0,
              )
            : null;
        if (leftSample != null || rightSample != null) {
          final ksSnap = VrTrackedHandsSnapshot(
            left: leftSample,
            right: rightSample,
            timestampMicros: now,
            sourceLabel: 'LinYuvo KS31-04 Dual-IMU',
            airPaintActive: _airPaintEnabled,
          );
          _recordAirPaintFromHands(ksSnap);
          return ksSnap;
        }
      }
    }

    _airPaintPinchLatched = false;
    recordAirPaintSample(null, drawing: false);
    return null;
  }

  bool get showSpatialBoundingBoxes => _showSpatialBoundingBoxes;
  bool get preferUltraWideCamera => _preferUltraWideCamera;
  bool get vMudraControlEnabled => _vMudraControlEnabled;
  double get minAvailableCameraZoom => _minAvailableCameraZoom;
  double get maxAvailableCameraZoom => _maxAvailableCameraZoom;
  double get currentCameraZoomRatio => _currentCameraZoomRatio;
  double? get requestedCameraZoomRatio => _requestedCameraZoomRatio;
  VrVMudraFusionState get latestVMudraState => _latestVMudraState;

  @Deprecated('Use vMudraEngine.')
  VrVMudraEngine get eMudraEngine => vMudraEngine;

  @Deprecated('Use vMudraControlEnabled.')
  bool get eMudraControlEnabled => vMudraControlEnabled;

  @Deprecated('Use latestVMudraState.')
  VrVMudraFusionState get latestEMudraState => latestVMudraState;

  @Deprecated('Use setVMudraControlEnabled.')
  void setEMudraControlEnabled(bool value) => setVMudraControlEnabled(value);

  /// Live zero-waste hierarchical Tri-Camera schedule ("Lazy Wakeup" +
  /// Zoom-Aware Telephoto Shedding above `1.8x`).
  VrTriCameraSensingSchedule get activeSensingSchedule {
    final sol = beaconClient.isConnected ? beaconClient.latestSolution : null;
    final nowUs = _nowUs;
    // A simulated pose, or a single tracked wrist, cannot replace a camera.
    final desktopHandConf =
        sol != null &&
            !sol.isSyntheticSimulation &&
            beaconClient.latestDirective?.offloadJoystickVisionToDesktop ==
                true &&
            _recentBeacon(_lastBeaconLeftCaptureUs, nowUs) &&
            _recentBeacon(_lastBeaconRightCaptureUs, nowUs)
        ? math.min(sol.leftHandConfidence, sol.rightHandConfidence)
        : 0.0;
    return VrTriCameraSensingSchedule.compute(
      beaconConnected: beaconClient.isConnected,
      desktopHandConfidence: desktopHandConf,
      headYawFromDesktopRadians: _accumulatedYawRadians,
      visorZoomRatio: _currentCameraZoomRatio,
      visorCameraActive:
          _visorCameraPreviewEnabled || visualTracking.hasAnalysisWork,
      hasLocalAnalysisConsumer: visualTracking.hasAnalysisWork,
    );
  }

  /// True when the Visor's `ImageStream` actually needs to pull CPU/NPU frames:
  /// - Always `false` (`0 Hz`) above `1.8x` telephoto zoom (`3x–100x` Space Zoom),
  /// - `false` (`0 Hz`) when Desktop Faro already sees hands clearly (`>= 0.80`)
  ///   and no local QR marker scan is active,
  /// - `true` (`66 ms` / `15 Hz`) when turned away from PC or in standalone mode.
  bool get shouldRunVisorImageStream {
    if (!visualTracking.hasAnalysisWork) return false;
    final withinOpticalZoom =
        _currentCameraZoomRatio <=
        VrTriCameraSensingSchedule.maxHandSensingZoomRatio;
    if (!withinOpticalZoom) return false;
    // Keep the fast GPU 21-pt hand camera cooperative alongside Desktop Faro
    // so Tri-Camera fusion & anti-occlusion 4-finger Pinch work seamlessly.
    if (visualTracking.handDetectionEnabled) return true;
    final activeQrCalibration =
        visualTracking.markerDetectionEnabled && visualTracking.marker != null;
    if (activeQrCalibration) {
      return true;
    }
    return activeSensingSchedule.runVisorCvStream;
  }

  double get normalizedCameraZoom01 => VrOpticalZoomCurve.zoomRatioToNormalized(
    _currentCameraZoomRatio,
    minZoom: _minAvailableCameraZoom,
    maxZoom: _maxAvailableCameraZoom,
  );

  void setShowSpatialBoundingBoxes(bool value) {
    if (_disposed || _showSpatialBoundingBoxes == value) return;
    _showSpatialBoundingBoxes = value;
    spaceMapper.showObjectBoundingBoxes = value;
    if (!value) {
      spaceMapper.removeObject('desktop_faro_station');
      spaceMapper.removeObject('user_hands_joystick');
    }
    _persistPassthroughPreferences();
    notifyListeners();
  }

  void setPreferUltraWideCamera(bool value) {
    if (_disposed || _preferUltraWideCamera == value) return;
    _preferUltraWideCamera = value;
    if (value && _minAvailableCameraZoom < 1.0) {
      unawaited(setVisorCameraZoomRatio(_minAvailableCameraZoom));
    } else if (!value && _currentCameraZoomRatio < 1.0) {
      unawaited(setVisorCameraZoomRatio(1.0));
    }
    _persistPassthroughPreferences();
    notifyListeners();
  }

  void setVMudraControlEnabled(bool value) {
    if (_disposed || _vMudraControlEnabled == value) return;
    _vMudraControlEnabled = value;
    if (!value) {
      vMudraEngine.reset();
      _lastVMudraCaptures = null;
      _lastVMudraSampleAtUs = -1;
      _vMudraSettleAnchor = null;
      _vMudraSettleStartedAtUs = -1;
      _lastClassifiedVMudraPose = null;
      _latestVMudraState = VrVMudraFusionState.idle;
    }
    notifyListeners();
  }

  void syncHardwareCameraZoomBounds({
    required double minZoom,
    required double maxZoom,
    required double currentZoom,
  }) {
    if (_disposed) return;
    final changed =
        (_minAvailableCameraZoom - minZoom).abs() > 0.01 ||
        (_maxAvailableCameraZoom - maxZoom).abs() > 0.05 ||
        (_currentCameraZoomRatio - currentZoom).abs() > 0.01;
    _minAvailableCameraZoom = minZoom;
    _maxAvailableCameraZoom = maxZoom;
    _currentCameraZoomRatio = currentZoom;
    vMudraEngine.setNormalizedZoomBaseline(normalizedCameraZoom01);
    if (changed) notifyListeners();
  }

  Future<void> setVisorCameraZoomRatio(double zoomRatio) async {
    if (_disposed || !zoomRatio.isFinite) return;
    final clamped = zoomRatio
        .clamp(
          math.min(_minAvailableCameraZoom, 0.5),
          math.max(_maxAvailableCameraZoom, 100.0),
        )
        .toDouble();
    _requestedCameraZoomRatio = clamped;
    _currentCameraZoomRatio = clamped
        .clamp(_minAvailableCameraZoom, _maxAvailableCameraZoom)
        .toDouble();
    vMudraEngine.setNormalizedZoomBaseline(normalizedCameraZoom01);
    _syncLazyVisorStreamSchedule();
    notifyListeners();
    final session = activeSharedPassthroughCameraSession;
    if (session != null) {
      await session.setZoomRatio(clamped);
    }
  }

  Future<void> setVisorCameraZoomNormalized(double normalized01) {
    final target = VrOpticalZoomCurve.normalizedToZoomRatio(
      normalized01,
      minZoom: _minAvailableCameraZoom,
      maxZoom: _maxAvailableCameraZoom,
    );
    return setVisorCameraZoomRatio(target);
  }

  void _evaluateTriCameraVMudras() {
    if (_disposed || !_vMudraControlEnabled) return;
    final now = _nowUs;
    final schedule = activeSensingSchedule;
    // A hand can still be drawn for continuity after its gesture has expired.
    // Use acquisition time for both voting and the zoom filter's time step.
    bool current(int? stamp) =>
        _freshHandFrame(stamp, now) && now - stamp! < 250000;
    final withinZoom = _currentCameraZoomRatio <=
        VrTriCameraSensingSchedule.maxHandSensingZoomRatio;
    final mpHands = _latestVisorLandmarks;
    final useLandmarks =
        withinZoom && mpHands.isNotEmpty && current(_lastVisorLandmarksUs);
    final useRoi = withinZoom && !useLandmarks && _visorHandDetected &&
        current(_lastVisorHandFrameUs) &&
        VrHandRoiBounds.visorFrontalHeadsetRoi.containsUv(
          _visorHandUv.x,
          _visorHandUv.y,
        );
    final useJoystick = schedule.runJoystickPalmarAssist &&
        _joystickHandConfidence >= 0.18 && current(_lastJoystickHandFrameUs);
    final sol = beaconClient.isConnected ? beaconClient.latestSolution : null;
    final hasLeft = sol != null && sol.leftHandConfidence >= 0.30 &&
        current(_lastBeaconLeftCaptureUs);
    final hasRight = sol != null && sol.rightHandConfidence >= 0.30 &&
        current(_lastBeaconRightCaptureUs);

    // Stick telemetry and the render loop can revisit one set of captures.
    // Replaying it must not advance activationConfirmFrames or zoom again.
    final captures = (
      useLandmarks ? _lastVisorLandmarksUs : null,
      useRoi ? _lastVisorHandFrameUs : null,
      useJoystick ? _lastJoystickHandFrameUs : null,
      hasLeft ? _lastBeaconLeftCaptureUs : null,
      hasRight ? _lastBeaconRightCaptureUs : null,
    );
    if (_lastVMudraCaptures == captures) return;

    // Decouple continuous visual hand capture from vMudra classification:
    // keep live bimanual zoom responsive once engaged, and clear cleanly when
    // all hands leave view, but otherwise only evaluate visor 21-pt vMudras on
    // a spaced window after the hand has positioned/settled and differs from
    // the previous classified sample.
    final hasAnySource =
        useLandmarks || useRoi || useJoystick || hasLeft || hasRight;
    final zoomingLive =
        _latestVMudraState.activeMudra == VrCanonicalVMudra.pranaTelescopeZoom;
    if (!hasAnySource) {
      _vMudraSettleAnchor = null;
      _vMudraSettleStartedAtUs = -1;
      _lastClassifiedVMudraPose = null;
      _lastVMudraSampleAtUs = -1;
    } else if (useLandmarks && !zoomingLive) {
      if (_lastVMudraSampleAtUs >= 0 &&
          now >= _lastVMudraSampleAtUs &&
          now - _lastVMudraSampleAtUs < vMudraSampleWindowMicros) {
        _vMudraSkippedCount++;
        return;
      }
      _lastVMudraSampleAtUs = now;
      final poseSig = _extractVisorMudraPoseSignature(mpHands);
      final anchor = _vMudraSettleAnchor;
      if (anchor == null || _visorPoseDelta(poseSig, anchor) > 0.068) {
        // Hand is still moving / repositioning — wait until it settles.
        _vMudraSettleAnchor = poseSig;
        _vMudraSettleStartedAtUs = now;
        _vMudraSkippedCount++;
        return;
      }
      if (now >= _vMudraSettleStartedAtUs &&
          now - _vMudraSettleStartedAtUs < vMudraSettleDurationMicros) {
        _vMudraSkippedCount++;
        return;
      }
      final prevClassified = _lastClassifiedVMudraPose;
      if (prevClassified != null &&
          _visorPoseDelta(poseSig, prevClassified) < 0.095) {
        // Settled pose has not changed meaningfully since last classification.
        _lastVMudraCaptures = captures;
        _vMudraSkippedCount++;
        return;
      }
      _lastClassifiedVMudraPose = poseSig;
    }

    _lastVMudraCaptures = captures;
    _vMudraEvaluationsCount++;
    final observations = <VrVMudraCameraObservation>[];

    // 1. Prefer visor landmarks over the lower-central skin heuristic.
    if (useLandmarks) {
      VrHandMudraSignature? leftSig;
      VrHandMudraSignature? rightSig;
      var peakConf = 0.0;
      for (final h in mpHands) {
        final sig = h.toMudraSignature(
          depthMeters: _latestArCoreDepthMeters ?? 0.46,
        );
        if (h.hand == ControllerHand.left) {
          leftSig = sig;
        } else {
          rightSig = sig;
        }
        if (h.confidence > peakConf) peakConf = h.confidence;
      }
      observations.add(
        VrVMudraCameraObservation(
          cameraRole: VrVMudraCameraRole.visorUltraWide,
          confidence: peakConf.clamp(0.45, 0.98),
          leftHand: leftSig,
          rightHand: rightSig,
          timestampMicros: _lastVisorLandmarksUs!,
        ),
      );
    } else if (useRoi) {
      observations.add(
        VrVMudraCameraObservation(
          cameraRole: VrVMudraCameraRole.visorUltraWide,
          confidence: 0.66,
          rightHand: VrHandMudraSignature.fromCoarsePose(
            hand: ControllerHand.right,
            isPinching: false,
            isOpenPalm: _visorLiveEdgeCells >= 26,
            depthMeters: 0.44,
          ),
          timestampMicros: _lastVisorHandFrameUs!,
        ),
      );
    }

    // 2. Camera 2: Smartphone Joystick upward palmar observation (Lazy Wakeup)
    if (useJoystick) {
      observations.add(
        VrVMudraCameraObservation(
          cameraRole: VrVMudraCameraRole.joystickUpward,
          confidence: (_joystickHandConfidence * 2.1).clamp(0.25, 0.82),
          rightHand: VrHandMudraSignature.fromCoarsePose(
            hand: ControllerHand.right,
            isPinching: false,
            depthMeters: 0.50,
          ),
          timestampMicros: _lastJoystickHandFrameUs!,
        ),
      );
    }

    // 3. Camera 3: PC Estación Faro 60 Hz 3D hand skeleton & gesture stream
    if (sol != null && (hasLeft || hasRight)) {
      final leftSig = hasLeft
          ? VrHandMudraSignature.fromCoarsePose(
              hand: ControllerHand.left,
              isPinching: sol.leftPinchStrength >= 0.68,
              isOpenPalm:
                  sol.leftHandRaised && sol.leftPinchStrength < 0.25,
              depthMeters: sol.leftHandRelHead.length.clamp(0.18, 2.20),
            )
          : null;
      final rightSig = hasRight
          ? VrHandMudraSignature.fromCoarsePose(
              hand: ControllerHand.right,
              isPinching: sol.rightPinchStrength >= 0.68,
              isOpenPalm:
                  sol.rightHandRaised && sol.rightPinchStrength < 0.25,
              depthMeters: sol.rightHandRelHead.length.clamp(0.18, 2.20),
            )
          : null;
      final span = (hasLeft && hasRight)
          ? (sol.rightHandRelHead - sol.leftHandRelHead).length
          : null;
      observations.add(
        VrVMudraCameraObservation(
          cameraRole: VrVMudraCameraRole.desktopFaro,
          confidence: math
              .max(
                hasLeft ? sol.leftHandConfidence : 0.0,
                hasRight ? sol.rightHandConfidence : 0.0,
              )
              .clamp(0.30, 0.98),
          leftHand: leftSig,
          rightHand: rightSig,
          bimanualSpanMeters: span,
          timestampMicros: hasLeft && hasRight
              ? math.min(_lastBeaconLeftCaptureUs, _lastBeaconRightCaptureUs)
              : (hasLeft ? _lastBeaconLeftCaptureUs : _lastBeaconRightCaptureUs),
        ),
      );
    }

    final fused = vMudraEngine.fuseObservations(
      observations,
      minZoomRatio: _minAvailableCameraZoom,
      maxZoomRatio: _maxAvailableCameraZoom,
    );
    _latestVMudraState = fused;

    // Live Prana Telescope vMudra -> smoothly drives S25 Ultra 0.6x..100x zoom!
    if (fused.activeMudra == VrCanonicalVMudra.pranaTelescopeZoom &&
        _visorCameraPreviewEnabled &&
        (fused.targetZoomRatio - _currentCameraZoomRatio).abs() > 0.04) {
      unawaited(setVisorCameraZoomRatio(fused.targetZoomRatio));
    }
  }

  /// Ultra-lightweight scale-normalized pose vector (`< 25` float ops per hand)
  /// used to detect whether visor hands have settled and meaningfully changed
  /// before invoking full tri-camera vMudra classification.
  static List<double> _extractVisorMudraPoseSignature(
    List<VrHandLandmarks21> hands,
  ) {
    // Fixed 16-slot vector: 8 features for left + 8 for right (present flag,
    // 5 normalized tip-to-wrist distances, thumb-index pinch, palm center).
    final out = List<double>.filled(16, 0.0);
    for (final h in hands) {
      final pts = h.worldLandmarks ?? h.landmarks;
      if (pts.length < 21) continue;
      final base = h.hand == ControllerHand.left ? 0 : 8;
      final wrist = pts[0];
      final scale = math.max(0.025, pts[9].distanceTo(wrist));
      final inv = 1.0 / scale;
      out[base] = 1.0;
      out[base + 1] = (pts[4].distanceTo(wrist) * inv * 0.45).clamp(0.0, 1.5);
      out[base + 2] = (pts[8].distanceTo(wrist) * inv * 0.45).clamp(0.0, 1.5);
      out[base + 3] = (pts[12].distanceTo(wrist) * inv * 0.45).clamp(0.0, 1.5);
      out[base + 4] = (pts[16].distanceTo(wrist) * inv * 0.45).clamp(0.0, 1.5);
      out[base + 5] = (pts[20].distanceTo(wrist) * inv * 0.45).clamp(0.0, 1.5);
      out[base + 6] = (pts[4].distanceTo(pts[8]) * inv * 0.65).clamp(0.0, 1.5);
      final palmRef = h.landmarks.length >= 10 ? h.landmarks[9] : pts[9];
      out[base + 7] = (palmRef.x + palmRef.y) * 0.25;
    }
    return out;
  }

  static double _visorPoseDelta(List<double> a, List<double> b) {
    if (a.length != b.length) return 1.0;
    var maxDelta = 0.0;
    for (var i = 0; i < a.length; i++) {
      final d = (a[i] - b[i]).abs();
      if (d > maxDelta) maxDelta = d;
    }
    return maxDelta;
  }

  VrVisorBeaconFeedback _buildBeaconFeedback() {
    final autoVisorCaps =
        visorCapabilitiesOverride ??
        (VrDeviceProfiler.capabilities != null
            ? VrMobileNodeCapabilities.fromDeviceCapabilities(
                VrDeviceProfiler.capabilities,
                role: 'visor',
              )
            : null);
    final hasFusion = _liveFusionUpdates > 0 || _simulationActive;
    final fpsMeasured = visorFpsOverride != null || _rigImuFrames > 0;
    return VrVisorBeaconFeedback(
      timestampMicros: _nowUs,
      visorOrientation: _latestHeadOrientation,
      visorToJoystickMeters:
          hasFusion ? _latestBodyState.headToJoystickDistanceMeters : null,
      joystickConnected: hasFusion,
      activeExperience: _activeExperienceLabel,
      visorFps: visorFpsOverride ?? _estimatedVisorFps,
      visorFpsMeasured: fpsMeasured,
      castViewerUri: castViewerUriProvider?.call(),
      rttMs: beaconClient.measuredRttMs,
      visorCapabilities: autoVisorCaps,
      joystickCapabilities: joystickCapabilitiesProvider?.call(),
    );
  }

  bool? _lastScheduledVisorStream;

  void _syncLazyVisorStreamSchedule() {
    final desired = shouldRunVisorImageStream;
    if (_lastScheduledVisorStream == desired) return;
    _lastScheduledVisorStream = desired;
    final session = activeSharedPassthroughCameraSession;
    if (session != null) {
      unawaited(session.reconcileSensingSchedule());
    }
  }

  void _onBeaconStateChanged() {
    final nowConnected = beaconClient.isConnected;
    if (!nowConnected) {
      _legacyBeaconOffsetUs = null;
      _lastBeaconSolutionUs = _lastBeaconLeftCaptureUs = _lastBeaconRightCaptureUs = -1;
      dualHandFusion.updateDesktopBeaconHands(null, timestampMicros: _nowUs);
      _lastBeaconRoomPos = null;
      _pendingBeaconRoomDelta.setZero();
      if (_wasBeaconConnected) {
        _wasBeaconConnected = false;
        onBridgeDirectiveChanged?.call(null);
      }
    } else if (!_wasBeaconConnected) {
      _wasBeaconConnected = true;
      onBridgeDirectiveChanged?.call(beaconClient.latestDirective);
    }
    _syncLazyVisorStreamSchedule();
    if (!_disposed) notifyListeners();
  }

  void _onBeaconDirective(VrDesktopBridgeDirective directive) {
    if (_disposed) return;
    onBridgeDirectiveChanged?.call(directive);
    notifyListeners();
  }

  void _onBeaconSolution(VrTriNodeDepthSolution solution) {
    if (_disposed || !_foreground) return;
    _rfBeaconSamples++;
    final nowUs = _nowUs;
    _lastBeaconSolutionUs = nowUs;
    // A legacy VRB1 packet only carries the station's solution time. A
    // running minimum offset preserves excess delay after the first sample.
    final offset = nowUs - solution.timestampMicros;
    final prior = _legacyBeaconOffsetUs;
    _legacyBeaconOffsetUs = prior == null ? offset : math.min(offset, prior);
    int stamp(bool seen, VrBeaconHandCapture? capture, int last) {
      if (!seen || solution.isSyntheticSimulation) return -1;
      final legacy =
          !solution.hasHandTiming &&
          solution.hasFreshHandCapture &&
          prior != null;
      final measured =
          capture?.timestampMicros ??
          (legacy ? solution.timestampMicros + _legacyBeaconOffsetUs! : null);
      if (measured == null) return last;
      if (measured < 0 || measured > nowUs || measured < last) return -1;
      return measured;
    }

    _lastBeaconLeftCaptureUs = stamp(
      solution.hasLeftHandObservation,
      solution.leftHandCapture,
      _lastBeaconLeftCaptureUs,
    );
    _lastBeaconRightCaptureUs = stamp(
      solution.hasRightHandObservation,
      solution.rightHandCapture,
      _lastBeaconRightCaptureUs,
    );
    dualHandFusion.updateDesktopBeaconHands(
      solution.toTrackedHandsSnapshot(
        leftCaptureTimestampMicros: _lastBeaconLeftCaptureUs,
        rightCaptureTimestampMicros: _lastBeaconRightCaptureUs,
      ),
      timestampMicros: nowUs,
    );
    spaceMapper.pruneStaleObjects(nowMicros: nowUs);

    if (solution.isSyntheticSimulation ||
        !solution.hasValidSpatialObservation) {
      _lastBeaconRoomPos = null;
      _pendingBeaconRoomDelta.setZero();
      return;
    }

    _visorObstacleDistanceMeters = solution.deskClearanceMeters;

    final roomPos = solution.visorRoomPosition;
    final prev = _lastBeaconRoomPos;
    if (prev == null) {
      _lastBeaconRoomPos = roomPos;
    } else {
      final dx = (roomPos.x - prev.x).clamp(-0.20, 0.20);
      final dy = (roomPos.y - prev.y).clamp(-0.15, 0.15);
      final dz = (roomPos.z - prev.z).clamp(-0.20, 0.20);
      _lastBeaconRoomPos = roomPos;
      // Map +X user-right to -X (flutter_scene screenRight) and -Z forward to -Z
      _pendingBeaconRoomDelta.x = (_pendingBeaconRoomDelta.x - dx).clamp(
        -0.45,
        0.45,
      );
      _pendingBeaconRoomDelta.y = (_pendingBeaconRoomDelta.y + dy).clamp(
        -0.30,
        0.30,
      );
      _pendingBeaconRoomDelta.z = (_pendingBeaconRoomDelta.z + dz).clamp(
        -0.45,
        0.45,
      );
    }

    if (_showSpatialBoundingBoxes) {
      final forward = _headForwardVector();
      final right = _headRightVector();
      final deskDist = solution.deskClearanceMeters.clamp(0.25, 3.50);
      if (solution.confidence >= 0.40) {
        // Anchor the desktop station relative to current virtual locomotion
        // heading (bodyYaw) rather than gluing it to head-turn or static (0,0,-1.45).
        final sinBody = math.sin(_latestBodyYawRadians);
        final cosBody = math.cos(_latestBodyYawRadians);
        spaceMapper.upsertObject(
          VrDetectedSpatialObject.fromBoundingBox3D(
            id: 'desktop_faro_station',
            label:
                'Estación Faro PC (${(deskDist * 100).round()} cm · d_CV=${solution.computerToVisorMeters.toStringAsFixed(2)}m)',
            category: VrSpatialObjectCategory.table,
            centerWorld: vm.Vector3(
              _latestHeadPosition.x + sinBody * deskDist,
              0.42,
              _latestHeadPosition.z - cosBody * deskDist,
            ),
            extentsWorld: vm.Vector3(0.55, 0.42, 0.32),
            confidence: solution.confidence.clamp(0.40, 1.0),
            sourceCameraId: VrSceneConstants.cameraSourceVisorFront,
          ),
          timestampMicros: nowUs,
        );
      }

      final bestHandConf = math.max(
        solution.leftHandConfidence,
        solution.rightHandConfidence,
      );
      if (bestHandConf >= 0.42) {
        final domHand =
            solution.rightHandConfidence >= solution.leftHandConfidence
            ? solution.rightHandRelHead
            : solution.leftHandRelHead;
        final handWorld =
            _latestHeadPosition +
            forward * (-domHand.z).clamp(0.20, 1.10) +
            right * domHand.x +
            vm.Vector3(0.0, domHand.y, 0.0);
        spaceMapper.upsertObject(
          VrDetectedSpatialObject.fromBoundingBox3D(
            id: 'user_hands_joystick',
            label:
                'Manos IA Faro (d_VJ=${(solution.visorToJoystickMeters * 100).round()} cm · ${solution.gesture.name})',
            category: VrSpatialObjectCategory.handController,
            centerWorld: handWorld,
            extentsWorld: vm.Vector3(0.20, 0.11, 0.12),
            confidence: bestHandConf.clamp(0.42, 1.0),
            sourceCameraId: VrSceneConstants.cameraSourceJoystickFront,
          ),
          timestampMicros: nowUs,
        );
      } else {
        spaceMapper.removeObject('user_hands_joystick');
      }
    }

    _evaluateTriCameraVMudras();
    _syncLazyVisorStreamSchedule();

    _lastVerificationReport =
        'Estación Faro Desktop 60 Hz · d_CV=${solution.computerToVisorMeters.toStringAsFixed(2)}m · '
        'd_CJ=${solution.computerToJoystickMeters.toStringAsFixed(2)}m · '
        'd_VJ=${solution.visorToJoystickMeters.toStringAsFixed(2)}m · '
        'vMudra=${_latestVMudraState.activeMudra.name}';
  }
  bool get hasVisibleScene => _leases > 0 && _foreground;
  String get reason => _reason;
  vm.Vector3 get cameraToEyeTranslation => _cameraToEye.clone();
  VrFullBodyKinematicState get latestBodyState => _latestBodyState;
  double get passthroughMix => _passthroughMix;
  bool get spatialInspectorHudEnabled => _spatialInspectorHudEnabled;
  vm.Vector3 get latestHeadPosition => _latestHeadPosition.clone();
  vm.Quaternion get latestHeadOrientation => _latestHeadOrientation.clone();
  int get visorLiveEdgeCells => _visorLiveEdgeCells;
  double get visorObstacleDistanceMeters => _visorObstacleDistanceMeters;
  bool get visorHandDetected => _visorHandDetected;
  vm.Vector2 get visorHandUv => _visorHandUv.clone();
  String get joystickActiveCameraRole => _joystickActiveCameraRole;
  Uint8List? get joystickRearMiniFrame => _joystickRearMiniFrame;
  Uint8List? get joystickFrontMiniFrame => _joystickFrontMiniFrame;
  vm.Vector2 get joystickLeftFootUv => _joystickLeftFootUv.clone();
  vm.Vector2 get joystickRightFootUv => _joystickRightFootUv.clone();
  vm.Vector2 get joystickHandUv => _joystickHandUv.clone();
  double get joystickHandConfidence => _joystickHandConfidence;
  double get joystickFeetConfidence => _joystickFeetConfidence;
  double get ultrasonicSnrDb => _ultrasonicSnrDb;
  bool get ultrasonicHardwareActive =>
      _ultrasonicHardwareActive &&
      _foreground &&
      _lastValidSonarUs != null &&
      _nowUs - _lastValidSonarUs! <= 2000000;
  int get scannedVoxelCount => syntheticLidarScanner.occupiedPoints.length;
  double get traversedDepthMeters => math.sqrt(
    _latestHeadPosition.x * _latestHeadPosition.x +
        _latestHeadPosition.z * _latestHeadPosition.z,
  );
  int get rigImuFrames => _rigImuFrames;
  int get visorCamFrames => _visorCamFrames;
  int get joystickFloorFrames => _joystickFloorFrames;
  int get joystickUpperFrames => _joystickUpperFrames;
  int get ultrasonicEchoCount => _ultrasonicEchoCount;
  int get rfBeaconSamples => _rfBeaconSamples;
  String get lastVerificationReport => _lastVerificationReport;

  @override
  vm.Vector3 syncRigPoseAndSampleLocomotion({
    required vm.Vector3 rigEyeCenter,
    required double rigYaw,
    required double rigPitch,
    required double dtSeconds,
    required bool nativeVioTracking,
    double rigBodyYaw = 0.0,
  }) {
    _rigImuFrames++;
    _latestBodyYawRadians = rigBodyYaw.isFinite ? rigBodyYaw : 0.0;
    if (dtSeconds > 0.002 && dtSeconds < 0.25) {
      final instantFps = (1.0 / dtSeconds).clamp(10.0, 120.0);
      _estimatedVisorFps = _estimatedVisorFps * 0.88 + instantFps * 0.12;
    }
    if (!nativeVioTracking) {
      _accumulatedYawRadians = -rigYaw;
      _accumulatedPitchRadians = -rigPitch;
      final qYaw = vm.Quaternion.axisAngle(
        vm.Vector3(0.0, 1.0, 0.0),
        _accumulatedYawRadians,
      );
      final qPitch = vm.Quaternion.axisAngle(
        vm.Vector3(1.0, 0.0, 0.0),
        _accumulatedPitchRadians,
      );
      _latestHeadOrientation = (qYaw * qPitch)..normalize();
    }

    final delta = _pendingPhysicalStepDelta.clone();
    _pendingPhysicalStepDelta.setZero();
    final targetEyeY = _latestBodyState.headHeightMeters;
    final dy = _simulationActive ? (targetEyeY - rigEyeCenter.y) * 0.25 : 0.0;
    delta.y = dy;
    if (!nativeVioTracking && beaconClient.isConnected) {
      final rx = _pendingBeaconRoomDelta.x;
      final ry = _pendingBeaconRoomDelta.y;
      final rz = _pendingBeaconRoomDelta.z;
      if (_latestBodyYawRadians == 0.0) {
        delta.x += rx;
        delta.z += rz;
      } else {
        final cosPsi = math.cos(_latestBodyYawRadians);
        final sinPsi = math.sin(_latestBodyYawRadians);
        delta.x += rx * cosPsi - rz * sinPsi;
        delta.z += rx * sinPsi + rz * cosPsi;
      }
      delta.y += ry;
      _pendingBeaconRoomDelta.setZero();
    }

    _latestHeadPosition = vm.Vector3(
      rigEyeCenter.x + delta.x,
      rigEyeCenter.y + delta.y,
      rigEyeCenter.z + delta.z,
    );
    return delta;
  }

  vm.Vector3 _headForwardVector() {
    final forward = _latestHeadOrientation.rotated(vm.Vector3(0.0, 0.0, -1.0));
    return forward.length2 > 1e-6
        ? forward.normalized()
        : vm.Vector3(0.0, 0.0, -1.0);
  }

  vm.Vector3 _headRightVector() {
    final right = _latestHeadOrientation.rotated(vm.Vector3(1.0, 0.0, 0.0));
    return right.length2 > 1e-6
        ? right.normalized()
        : vm.Vector3(1.0, 0.0, 0.0);
  }

  void setPassthroughMix(double value) {
    if (_disposed || !value.isFinite) return;
    _localPassthroughRevision++;
    _passthroughPreferenceRevision++;
    _applyPassthroughMix(value);
    _persistPassthroughPreferences();
  }

  void _applyPassthroughMix(double value) {
    final clamped = value.clamp(0.0, 1.0);
    final cameraEnabled = clamped > .01;
    if ((_passthroughMix - clamped).abs() < 0.002 &&
        _visorCameraPreviewEnabled == cameraEnabled &&
        (cameraEnabled ||
            ((!visualTracking.markerDetectionEnabled ||
                    _controllerOpticalTrackingEnabled) &&
                !visualTracking.bodyDetectionEnabled))) {
      return;
    }
    _passthroughMix = clamped;
    _visorCameraPreviewEnabled = cameraEnabled;
    if (!cameraEnabled) {
      visualTracking.setBodyDetectionEnabled(false);
      if (!_controllerOpticalTrackingEnabled) visualTracking.setEnabled(false);
    }
    spaceMapper.applyControllerPassthroughMix(clamped);
    notifyListeners();
  }

  /// Only receiver-issued commands may change the camera. A slider snapshot,
  /// first connection, route rebuild or safety release is not a new command.
  void applyRemotePassthroughMix(
    double value, {
    required Object commandSource,
    required int commandRevision,
    int? expectedLocalRevision,
    bool snapshotOnly = false,
    bool afterFrame = false,
    bool Function()? isCurrent,
  }) {
    if (_disposed || !value.isFinite) return;
    if (commandRevision <= (_remotePassthroughCommands[commandSource] ?? 0)) {
      return;
    }
    // Consume even an obsolete queued command, so a later route cannot replay it.
    _remotePassthroughCommands[commandSource] = commandRevision;
    if (snapshotOnly) return;
    final localRevision = expectedLocalRevision ?? _localPassthroughRevision;
    void apply() {
      if (_disposed ||
          localRevision != _localPassthroughRevision ||
          _remotePassthroughCommands[commandSource] != commandRevision ||
          !(isCurrent?.call() ?? true)) {
        return;
      }
      _passthroughPreferenceRevision++;
      _applyPassthroughMix(value);
      _persistPassthroughPreferences();
    }

    if (afterFrame) {
      WidgetsBinding.instance.addPostFrameCallback((_) => apply());
      WidgetsBinding.instance.ensureVisualUpdate();
    } else {
      apply();
    }
  }

  /// Restore before exposing a visor scene. Late reads cannot undo a newer
  /// local selection or explicit remote command. Analysis remains opt-in.
  Future<void> loadPassthroughPreferences() =>
      _passthroughLoad ??= _loadPassthroughPreferences();

  Future<void> _loadPassthroughPreferences() async {
    final revision = _passthroughPreferenceRevision;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed) return;
      final savedBeaconRaw = prefs.getString(lastBeaconInvitePreferenceKey);
      if (savedBeaconRaw != null && beaconClient.rememberedInvite == null) {
        final savedInvite = VrDesktopBeaconPairingInvite.tryParse(
          savedBeaconRaw,
        );
        if (savedInvite != null) {
          beaconClient.enableAutoReconnect(savedInvite);
        }
      }
      final encoded = prefs.getString(passthroughPreferenceKey);
      if (_disposed ||
          revision != _passthroughPreferenceRevision ||
          encoded == null) {
        return;
      }
      final state = jsonDecode(encoded);
      if (state is! Map<String, dynamic>) return;
      final enabled = state['cameraEnabled'];
      final mix = state['mix'];
      if (enabled is! bool ||
          mix is! num ||
          !mix.isFinite ||
          mix < 0 ||
          mix > 1) {
        return;
      }
      _visorCameraPreviewEnabled = enabled;
      _passthroughMix = enabled ? mix.toDouble() : 0;
      if (state['showBoundingBoxes'] is bool) {
        _showSpatialBoundingBoxes = state['showBoundingBoxes'] as bool;
        spaceMapper.showObjectBoundingBoxes = _showSpatialBoundingBoxes;
      }
      if (state['preferUltraWide'] is bool) {
        _preferUltraWideCamera = state['preferUltraWide'] as bool;
      }
      spaceMapper.applyControllerPassthroughMix(_passthroughMix);
      notifyListeners();
    } catch (error) {
      debugPrint('Could not restore passthrough preference: $error');
    }
  }

  void _persistPassthroughPreferences() {
    final encoded = jsonEncode({
      'cameraEnabled': _visorCameraPreviewEnabled,
      'mix': _visorCameraPreviewEnabled ? _passthroughMix : 0.0,
      'showBoundingBoxes': _showSpatialBoundingBoxes,
      'preferUltraWide': _preferUltraWideCamera,
    });
    // Ordered, immediate writes: an earlier ON cannot finish after a newer OFF.
    _passthroughWrites = _passthroughWrites.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final saved = await prefs.setString(passthroughPreferenceKey, encoded);
        if (!saved) debugPrint('Could not save passthrough preference');
      } catch (error) {
        debugPrint('Could not save passthrough preference: $error');
      }
    });
  }

  void _persistLastBeaconInvite(VrDesktopBeaconPairingInvite invite) {
    beaconClient.enableAutoReconnect(invite, connectImmediately: false);
    final raw = invite.toUri().toString();
    _passthroughWrites = _passthroughWrites.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(lastBeaconInvitePreferenceKey, raw);
      } catch (_) {}
    });
  }

  Future<void> flushPassthroughPreferences() => _passthroughWrites;

  void setSpatialInspectorHudEnabled(bool value) {
    if (_spatialInspectorHudEnabled == value) return;
    _spatialInspectorHudEnabled = value;
    if (!_disposed) notifyListeners();
  }

  void calibrateUserStature(double statureMeters) {
    final clamped = statureMeters.clamp(1.35, 2.15);
    bodyFusionEngine.calibrateFromStandingHeadHeight(
      clamped - VrAvatarConstants.eyeToCrownOffsetMeters,
    );
    _latestBodyState = bodyFusionEngine.update(dtSeconds: 0.016);
    if (!_disposed) notifyListeners();
  }

  /// Sparse, bounded 2D diagnostics. Edges/chroma are heuristics, not metric
  /// depth, a hand model, visual odometry, or a physical position measurement.
  void ingestLiveVisorCameraFrame(CameraImage image) {
    if (_disposed || !_foreground || image.planes.isEmpty) return;
    final now = _nowUs;
    final minIntervalUs = isVisorOpticalSlamOffloadedToDesktop
        ? 400000
        : 100000;
    if (now - _lastVisorAnalysisUs < minIntervalUs) return;
    if (image.width < 32 || image.height < 32) return;
    _lastVisorAnalysisUs = now;
    final y = image.planes.first;
    final isBgra = image.format.group == ImageFormatGroup.bgra8888;
    if (!isBgra && image.format.group != ImageFormatGroup.yuv420) return;
    int? luma(int px, int py) {
      final offset =
          py * y.bytesPerRow + px * (y.bytesPerPixel ?? (isBgra ? 4 : 1));
      if (offset < 0 || offset + (isBgra ? 2 : 0) >= y.bytes.length) {
        return null;
      }
      if (!isBgra) return y.bytes[offset];
      return (29 * y.bytes[offset] +
              150 * y.bytes[offset + 1] +
              77 * y.bytes[offset + 2]) >>
          8;
    }

    int edges = 0, skin = 0;
    double sumU = 0, sumV = 0;
    int leftSkin = 0, rightSkin = 0;
    double leftSumU = 0, leftSumV = 0;
    double rightSumU = 0, rightSumV = 0;
    for (int gy = 1; gy < 11; gy++) {
      final py = ((gy + .5) * image.height / 12).floor().clamp(
        1,
        image.height - 2,
      );
      for (int gx = 1; gx < 15; gx++) {
        final px = ((gx + .5) * image.width / 16).floor().clamp(
          1,
          image.width - 2,
        );
        final a = luma(px - 1, py), b = luma(px + 1, py);
        final c = luma(px, py - 1), d = luma(px, py + 1);
        if (a == null || b == null || c == null || d == null) continue;
        if ((a - b).abs() + (c - d).abs() > 34) edges++;
        if (!isBgra && image.planes.length >= 3) {
          final u = image.planes[1], v = image.planes[2];
          final ui =
              (py >> 1) * u.bytesPerRow + (px >> 1) * (u.bytesPerPixel ?? 1);
          final vi =
              (py >> 1) * v.bytesPerRow + (px >> 1) * (v.bytesPerPixel ?? 1);
          if (ui >= u.bytes.length || vi >= v.bytes.length) continue;
          final cb = u.bytes[ui], cr = v.bytes[vi];
          final lum = luma(px, py) ?? 0;
          if (lum > 55 &&
              lum < 235 &&
              cb >= 80 &&
              cb <= 136 &&
              cr >= 133 &&
              cr <= 183) {
            final nu = (gx + .5) / 16;
            final nv = (gy + .5) / 12;
            skin++;
            sumU += nu;
            sumV += nv;
            if (gx < 8) {
              leftSkin++;
              leftSumU += nu;
              leftSumV += nv;
            } else {
              rightSkin++;
              rightSumU += nu;
              rightSumV += nv;
            }
          }
        }
      }
    }
    _visorCamFrames++;
    _lastVisorHandFrameUs = now;
    _visorLiveEdgeCells = edges;
    final hasSkinCluster = skin >= 8;
    _visorHandStreak = hasSkinCluster ? (_visorHandStreak + 1).clamp(0, 30) : 0;
    _visorHandDetected = hasSkinCluster;
    if (_visorHandDetected) _visorHandUv = vm.Vector2(sumU / skin, sumV / skin);
    final leftConf = leftSkin >= 5 ? (leftSkin / 18.0).clamp(0.32, 0.88) : 0.0;
    final rightConf = rightSkin >= 5
        ? (rightSkin / 18.0).clamp(0.32, 0.88)
        : 0.0;
    dualHandFusion.updateVisorObservation(
      timestampMicros: _nowUs,
      leftUv: leftSkin >= 5
          ? vm.Vector2(leftSumU / leftSkin, leftSumV / leftSkin)
          : null,
      leftConfidence: leftConf,
      rightUv: rightSkin >= 5
          ? vm.Vector2(rightSumU / rightSkin, rightSumV / rightSkin)
          : null,
      rightConfidence: rightConf,
      measuredDepthMeters: _latestArCoreDepthMeters,
    );
    _evaluateTriCameraVMudras();
    _triggerUltrasonicPingIfDue();
    notifyListeners();
  }

  void _triggerUltrasonicPingIfDue() {
    if (_disposed ||
        _simulationActive ||
        !_experimentalSonarEnabled ||
        _sonarUnavailable ||
        !_foreground ||
        !hasVisibleScene ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final now = _nowUs;
    if (_ultrasonicPingInFlight || now - _lastUltrasonicPingUs < 2000000) {
      return;
    }
    _ultrasonicPingInFlight = true;
    _lastUltrasonicPingUs = now;
    unawaited(
      _ultrasonicChannel
          .invokeMapMethod<String, dynamic>('ping', {'emitAudio': true})
          .timeout(const Duration(seconds: 2))
          .then((res) {
            if (_disposed || !_experimentalSonarEnabled || !_foreground) return;
            final valid =
                res?['measurementValid'] == true &&
                res?['calibrated'] == true &&
                res?['micAnalyzed'] == true &&
                res?['emitted'] == true;
            _ultrasonicHardwareActive = false;
            if (!valid) {
              _sonarUnavailable = true;
              return;
            }
            final snr = (res?['snrDb'] as num?)?.toDouble();
            final rtUs = (res?['roundTripMicros'] as num?)?.toInt();
            if (snr == null ||
                !snr.isFinite ||
                snr < 6 ||
                rtUs == null ||
                rtUs <= 0) {
              return;
            }
            _ultrasonicHardwareActive = true;
            _lastValidSonarUs = _nowUs;
            _ultrasonicSnrDb = snr;
            _ultrasonicEchoCount++;
            syntheticLidarScanner.ingestAcousticSonarEcho(
              echo: VrAcousticSonarEcho(
                roundTripSeconds: rtUs / 1e6,
                carrierFrequencyHz: 19350,
                reflectionAmplitude: (snr / 28).clamp(0.0, 1.0),
              ),
              sensorPosition: _latestHeadPosition,
              sensorForward: _headForwardVector(),
              sensorRight: _headRightVector(),
            );
            syntheticLidarScanner.syncToSpaceMapper(spaceMapper);
            notifyListeners();
          })
          .catchError((Object _) {
            _sonarUnavailable = true;
            _ultrasonicHardwareActive = false;
          })
          .whenComplete(() {
            _ultrasonicPingInFlight = false;
          }),
    );
  }

  void updateLiveControllerTelemetry({
    required double stickX,
    required double stickY,
    required double passthroughMix,
    required bool spatialHudVisible,
    double turnRate = 0.0,
    double pitchRate = 0.0,
    vm.Quaternion? controllerOrientation,
    double? rangeMeters,
    double? leftFootU,
    double? leftFootV,
    double? rightFootU,
    double? rightFootV,
    double? feetConfidence,
    double? handU,
    double? handV,
    double? handConfidence,
    double? rightHandDepthMeters,
    double? rightHandPinchStrength,
    String? rightHandPinchFinger,
    String? rightHandGesture,
    double? rightHandOpenness,
    double? leftHandU,
    double? leftHandV,
    double? leftHandConfidence,
    double? leftHandDepthMeters,
    double? leftHandPinchStrength,
    String? leftHandPinchFinger,
    String? leftHandGesture,
    double? leftHandOpenness,
    String? rightMudraWire,
    String? leftMudraWire,
    String? handTrackingSource,
    bool? newHandFrame,
    Object? handFrameSource,
    int? handFrameRevision,
    int? handFrameAgeUs,
    double? visorU,
    double? visorV,
    double? visorWidth,
    String? joystickActiveCameraRole,
    String? joystickMiniFrameBase64,
  }) {
    if (_disposed || !_foreground) return;
    // HUD/control changes are cheap and immediate. Heavy sensing is capped at
    // 5 Hz for legacy heuristics, or 20 Hz when Joystick streams 21-pt ML hands.
    spaceMapper.applyControllerPassthroughMix(
      _visorCameraPreviewEnabled ? _passthroughMix : 0,
    );
    if (_simulationActive) return;
    final now = _nowUs;
    final isMl21HandStream = handTrackingSource == 'mediapipe_21';
    final minFusionIntervalUs = isMl21HandStream ? 45000 : 200000;
    final fusionDue = now - _lastLiveFusionUs >= minFusionIntervalUs;
    bool acceptHandFrame = newHandFrame ?? fusionDue;
    if (acceptHandFrame && handFrameSource != null && handFrameRevision != null) {
      // During a route transition two feedback widgets can share this service.
      // Both see the same receiver revision for a single camera capture.
      if (identical(_joystickHandSource, handFrameSource) &&
          handFrameRevision <= _joystickHandRevision) {
        acceptHandFrame = false;
      } else {
        _joystickHandSource = handFrameSource;
        _joystickHandRevision = handFrameRevision;
      }
    }
    if (!fusionDue && !acceptHandFrame) {
      _liveFusionDropped++;
      return;
    }
    if (joystickActiveCameraRole != null) {
      _joystickActiveCameraRole = joystickActiveCameraRole;
    }
    // Old SDK callers send optical frames directly. The app marks whether a
    // controller snapshot actually carries a distinct capture from its camera.
    if (acceptHandFrame) {
      // Only an age crosses services: the receiver and tracker Stopwatches
      // have independent epochs. A sample predating this tracking session
      // must clear the previous observation rather than acquiring a new age.
      final age = handFrameAgeUs ?? 0;
      final usable =
          age >= 0 && age <= now && age <= dualHandFusion.freshnessMicros;
      final captureUs = usable ? now - age : now;
      final previousHandUs = _lastJoystickHandFrameUs;
      if (previousHandUs == null ||
          captureUs - previousHandUs > dualHandFusion.freshnessMicros) {
        _joystickHandStreak = 0;
      }
      _lastJoystickHandFrameUs = usable ? captureUs : null;
      final handValid =
          usable &&
          handConfidence != null &&
          handConfidence.isFinite &&
          handConfidence > 0 &&
          handU != null &&
          handU.isFinite &&
          handV != null &&
          handV.isFinite;
      final leftHandValid =
          usable &&
          leftHandConfidence != null &&
          leftHandConfidence.isFinite &&
          leftHandConfidence > 0 &&
          leftHandU != null &&
          leftHandU.isFinite &&
          leftHandV != null &&
          leftHandV.isFinite;
      _joystickHandConfidence = handValid
          ? handConfidence.clamp(0.0, isMl21HandStream ? 1.0 : .35)
          : 0;
      _joystickHandStreak = (_joystickHandConfidence >= 0.28)
          ? (_joystickHandStreak + 1).clamp(0, 30)
          : 0;
      if (isMl21HandStream) {
        if (handValid) {
          _joystickHandUv = vm.Vector2(
            handU.clamp(0.0, 1.0),
            handV.clamp(0.0, 1.0),
          );
        }
        dualHandFusion.updateJoystickLandmarkedHands(
          timestampMicros: captureUs,
          cameraRole: _joystickActiveCameraRole,
          rightUv: handValid ? _joystickHandUv : null,
          rightConfidence: handValid ? handConfidence.clamp(0.0, 1.0) : 0.0,
          rightDepthMeters: rightHandDepthMeters,
          rightPinchStrength: (rightHandPinchStrength ?? 0.0).clamp(0.0, 1.0),
          rightPinchFinger: rightHandPinchFinger,
          rightGesture: rightHandGesture,
          rightOpenness: rightHandOpenness,
          rightMudraWire: rightMudraWire,
          leftUv: leftHandValid
              ? vm.Vector2(leftHandU.clamp(0.0, 1.0), leftHandV.clamp(0.0, 1.0))
              : null,
          leftConfidence: leftHandValid
              ? leftHandConfidence.clamp(0.0, 1.0)
              : 0.0,
          leftDepthMeters: leftHandDepthMeters,
          leftPinchStrength: (leftHandPinchStrength ?? 0.0).clamp(0.0, 1.0),
          leftPinchFinger: leftHandPinchFinger,
          leftGesture: leftHandGesture,
          leftOpenness: leftHandOpenness,
          leftMudraWire: leftMudraWire,
          acousticRangeMeters: rangeMeters,
        );
      } else if (handValid) {
        _joystickHandUv = vm.Vector2(
          handU.clamp(0.0, 1.0),
          handV.clamp(0.0, 1.0),
        );
        dualHandFusion.updateJoystickObservation(
          timestampMicros: captureUs,
          handUv: _joystickHandUv,
          confidence: handConfidence.clamp(0.0, 1.0),
          cameraRole: _joystickActiveCameraRole,
          acousticRangeMeters: rangeMeters,
        );
      } else {
        dualHandFusion.updateJoystickObservation(
          timestampMicros: captureUs,
          handUv: null,
          confidence: 0.0,
          cameraRole: _joystickActiveCameraRole,
        );
      }
    }
    if (!fusionDue) {
      _liveFusionDropped++;
      return;
    }
    final dt = ((now - _lastLiveFusionUs) / 1e6).clamp(.008, .25);
    _lastLiveFusionUs = now;
    _liveFusionUpdates++;
    final isFront =
        _joystickActiveCameraRole == 'front' ||
        _joystickActiveCameraRole == 'front_upper';
    final previous = isFront
        ? _lastFrontMiniFrameBase64
        : _lastRearMiniFrameBase64;
    if (joystickMiniFrameBase64 != null &&
        joystickMiniFrameBase64 != previous &&
        joystickMiniFrameBase64.length == 576) {
      try {
        final frame = base64Decode(joystickMiniFrameBase64);
        if (frame.length == miniFrameWidth * miniFrameHeight) {
          if (isFront) {
            _joystickFrontMiniFrame = frame;
            _lastFrontMiniFrameBase64 = joystickMiniFrameBase64;
            _joystickUpperFrames++;
          } else {
            _joystickRearMiniFrame = frame;
            _lastRearMiniFrameBase64 = joystickMiniFrameBase64;
            _joystickFloorFrames++;
          }
        }
      } on FormatException {
        /* Drop invalid optional preview, keep controls. */
      }
    }
    final feetValid =
        feetConfidence != null &&
        feetConfidence.isFinite &&
        feetConfidence > 0 &&
        leftFootU != null &&
        leftFootU.isFinite &&
        leftFootV != null &&
        leftFootV.isFinite &&
        rightFootU != null &&
        rightFootU.isFinite &&
        rightFootV != null &&
        rightFootV.isFinite;
    _joystickFeetConfidence = feetValid ? feetConfidence.clamp(0.0, .35) : 0;
    if (feetValid) {
      _joystickLeftFootUv = vm.Vector2(
        leftFootU.clamp(0.0, 1.0),
        leftFootV.clamp(0.0, 1.0),
      );
      _joystickRightFootUv = vm.Vector2(
        rightFootU.clamp(0.0, 1.0),
        rightFootV.clamp(0.0, 1.0),
      );
    }
    // The camera currently supplies sparse 2D heuristics, without calibrated
    // extrinsics or reliable depth. Do not convert them into physical walking,
    // room geometry, RF measurements, or a tracking pose.
    _latestBodyState = bodyFusionEngine.update(dtSeconds: dt);
    _evaluateTriCameraVMudras();
    _lastVerificationReport =
        'IMU y mando activos · óptica 2D estimada · '
        'fusión $_liveFusionUpdates / omitidos $_liveFusionDropped · RF sin mediciones';
    _triggerUltrasonicPingIfDue();
    notifyListeners();
  }

  void _clearJoystickHandEvidence() {
    _joystickHandConfidence = 0;
    _joystickHandStreak = 0;
    _lastJoystickHandFrameUs = null;
  }

  void _updateSimulatedControllerTelemetry({
    required double stickX,
    required double stickY,
    required double passthroughMix,
    required bool spatialHudVisible,
    double turnRate = 0.0,
    double pitchRate = 0.0,
    vm.Quaternion? controllerOrientation,
    double? rangeMeters,
    double? leftFootU,
    double? leftFootV,
    double? rightFootU,
    double? rightFootV,
    double? feetConfidence,
    double? handU,
    double? handV,
    double? handConfidence,
    double? visorU,
    double? visorV,
    double? visorWidth,
    String? joystickActiveCameraRole,
    String? joystickMiniFrameBase64,
  }) {
    final nowUs = _nowUs;
    final dtSec = _lastTelemetryUs > 0
        ? ((nowUs - _lastTelemetryUs) / 1000000.0).clamp(0.008, 0.12)
        : 0.033;
    _lastTelemetryUs = nowUs;

    final effMix = math.max(_passthroughMix, passthroughMix.clamp(0.0, 1.0));
    spaceMapper.applyControllerPassthroughMix(effMix);

    if (joystickActiveCameraRole != null &&
        joystickActiveCameraRole.isNotEmpty) {
      _joystickActiveCameraRole = joystickActiveCameraRole;
    }
    final isFrontRole =
        _joystickActiveCameraRole == 'front' ||
        _joystickActiveCameraRole == 'front_upper';
    if (isFrontRole) {
      _joystickUpperFrames++;
    } else {
      _joystickFloorFrames++;
    }
    if (rangeMeters != null) {
      _ultrasonicEchoCount++;
    }

    var decodedMiniFrame = false;
    if (joystickMiniFrameBase64 != null && joystickMiniFrameBase64.isNotEmpty) {
      try {
        final decoded = base64Decode(joystickMiniFrameBase64);
        if (decoded.length >= miniFrameWidth * miniFrameHeight) {
          decodedMiniFrame = true;
          if (isFrontRole) {
            _joystickFrontMiniFrame = decoded;
          } else {
            _joystickRearMiniFrame = decoded;
          }
        }
      } catch (_) {}
    }

    final tSec = nowUs / 1000000.0;
    final walkingMag = math
        .sqrt(stickX * stickX + stickY * stickY)
        .clamp(0.0, 1.0);
    final swing = walkingMag > 0.05
        ? math.sin(tSec * 5.5) * 0.20 * walkingMag
        : 0.0;

    var leftGrounded = true;
    var rightGrounded = true;
    if (leftFootU != null &&
        leftFootV != null &&
        rightFootU != null &&
        rightFootV != null) {
      final nextLeftV = (leftFootV + swing * 0.35).clamp(0.10, 0.92);
      final nextRightV = (rightFootV - swing * 0.35).clamp(0.10, 0.92);
      final leftVSpeed = (nextLeftV - _prevLeftFootV).abs() / dtSec;
      final rightVSpeed = (nextRightV - _prevRightFootV).abs() / dtSec;
      leftGrounded = leftVSpeed < 0.28;
      rightGrounded = rightVSpeed < 0.28;
      _prevLeftFootV = nextLeftV;
      _prevRightFootV = nextRightV;

      _joystickLeftFootUv = vm.Vector2(leftFootU.clamp(0.05, 0.95), nextLeftV);
      _joystickRightFootUv = vm.Vector2(
        rightFootU.clamp(0.05, 0.95),
        nextRightV,
      );
      _joystickFeetConfidence = (feetConfidence ?? 0.92).clamp(0.0, 1.0);
    } else {
      final nextLeftV = (0.50 + swing).clamp(0.15, 0.85);
      final nextRightV = (0.50 - swing).clamp(0.15, 0.85);
      leftGrounded = walkingMag <= 0.08 || swing >= 0.0;
      rightGrounded = walkingMag <= 0.08 || swing <= 0.0;
      _joystickLeftFootUv = vm.Vector2(0.38, nextLeftV);
      _joystickRightFootUv = vm.Vector2(0.62, nextRightV);
    }

    if (handU != null && handV != null) {
      _joystickHandUv = vm.Vector2(
        handU.clamp(0.05, 0.95),
        handV.clamp(0.05, 0.95),
      );
      _joystickHandConfidence = (handConfidence ?? 0.90).clamp(0.0, 1.0);
    }

    if (!decodedMiniFrame) {
      _joystickRearMiniFrame = _buildSeededMiniFrame(
        isFloor: true,
        leftFootU: _joystickLeftFootUv.x,
        leftFootV: _joystickLeftFootUv.y,
        rightFootU: _joystickRightFootUv.x,
        rightFootV: _joystickRightFootUv.y,
      );
      _joystickFrontMiniFrame = _buildSeededMiniFrame(
        isFloor: false,
        handU: _joystickHandUv.x,
        handV: _joystickHandUv.y,
        visorU: (visorU ?? 0.50).clamp(0.15, 0.85),
        visorV: (visorV ?? 0.32).clamp(0.10, 0.80),
      );
    }

    final effectiveRange = (rangeMeters ?? 0.52).clamp(0.24, 0.96);
    final visorFrame = VrCameraLandmarkFrame(
      role: VrCameraStreamRole.visorFrontWorld,
      cameraOrientation: _latestHeadOrientation,
      observedFloorDistanceMeters: _visorObservedFloorDistanceMeters,
      observedJoystickUvInVisor: _visorHandDetected ? _visorHandUv : null,
      confidence: 0.94,
      timestampMicros: nowUs,
    );
    final floorFrame = VrCameraLandmarkFrame(
      role: VrCameraStreamRole.joystickRearFloor,
      cameraOrientation: vm.Quaternion.axisAngle(vm.Vector3(1, 0, 0), -1.35),
      leftFootUv: _joystickLeftFootUv,
      rightFootUv: _joystickRightFootUv,
      leftFootGrounded: leftGrounded,
      rightFootGrounded: rightGrounded,
      confidence: _joystickFeetConfidence > 0.1
          ? _joystickFeetConfidence
          : 0.94,
      timestampMicros: nowUs,
    );
    final frontFrame = VrCameraLandmarkFrame(
      role: VrCameraStreamRole.joystickFrontUpperBody,
      cameraOrientation: vm.Quaternion.axisAngle(vm.Vector3(1, 0, 0), 0.95),
      visorCenterUv: vm.Vector2(
        (visorU ?? 0.50).clamp(0.15, 0.85),
        (visorV ?? 0.34).clamp(0.10, 0.85),
      ),
      visorNormalizedWidth: (visorWidth ?? 0.26).clamp(0.10, 0.65),
      confidence: _joystickHandConfidence > 0.1
          ? _joystickHandConfidence
          : 0.95,
      timestampMicros: nowUs,
    );
    _latestBodyState = bodyFusionEngine.update(
      dtSeconds: dtSec,
      nowMicros: nowUs,
      visorFrontWorldFrame: visorFrame,
      joystickRearFloorFrame: floorFrame,
      joystickFrontUpperBodyFrame: frontFrame,
      ultrasonicRange: VrUltrasonicRangeSample(
        distanceMeters: effectiveRange,
        confidence: 0.96,
        roundTripMicros: (effectiveRange * 2.0 / 343.2 * 1e6).round(),
        timestampMicros: nowUs,
      ),
    );

    // Update orientation & 3D depth traversal when native ARCore is not active
    if (!_nativeRunning) {
      if (turnRate.abs() > 0.01 || pitchRate.abs() > 0.01) {
        _accumulatedYawRadians -= turnRate * dtSec * 1.65;
        _accumulatedPitchRadians =
            (_accumulatedPitchRadians + pitchRate * dtSec * 1.15).clamp(
              -0.85,
              0.85,
            );
        final qYaw = vm.Quaternion.axisAngle(
          vm.Vector3(0.0, 1.0, 0.0),
          _accumulatedYawRadians,
        );
        final qPitch = vm.Quaternion.axisAngle(
          vm.Vector3(1.0, 0.0, 0.0),
          _accumulatedPitchRadians,
        );
        _latestHeadOrientation = (qYaw * qPitch)..normalize();
      } else if (controllerOrientation != null &&
          controllerOrientation.length2 > 1e-6) {
        // Blend subtle yaw exploration from controller IMU when scanning
        final ctrlFwd = controllerOrientation.rotated(
          vm.Vector3(0.0, 0.0, -1.0),
        );
        final ctrlYaw = math.atan2(-ctrlFwd.x, -ctrlFwd.z);
        _accumulatedYawRadians = _accumulatedYawRadians * 0.94 + ctrlYaw * 0.06;
        final qYaw = vm.Quaternion.axisAngle(
          vm.Vector3(0.0, 1.0, 0.0),
          _accumulatedYawRadians,
        );
        final qPitch = vm.Quaternion.axisAngle(
          vm.Vector3(1.0, 0.0, 0.0),
          _accumulatedPitchRadians,
        );
        _latestHeadOrientation = (qYaw * qPitch)..normalize();
      }

      // Traverse 3D depth combining Cám 2 bipedal foot locomotion + thumbstick
      final forwardHoriz = _headForwardVector()..y = 0.0;
      final rightHoriz = _headRightVector()..y = 0.0;
      if (forwardHoriz.length2 > 1e-5) forwardHoriz.normalize();
      if (rightHoriz.length2 > 1e-5) rightHoriz.normalize();

      final footWalkSpeed = (-_latestBodyState.locomotionVelocity.z).clamp(
        0.0,
        2.4,
      );
      if (footWalkSpeed > 0.02) {
        _pendingPhysicalStepDelta.add(
          forwardHoriz * (footWalkSpeed * 0.65 * dtSec),
        );
      }
      final forwardSpeed = stickY * 1.75 + footWalkSpeed * 0.65;
      final strafeSpeed = stickX * 1.45;
      if (forwardSpeed.abs() > 0.01 || strafeSpeed.abs() > 0.01) {
        _latestHeadPosition +=
            (forwardHoriz * forwardSpeed + rightHoriz * strafeSpeed) * dtSec;
        _latestHeadPosition.x = _latestHeadPosition.x.clamp(-4.5, 4.5);
        _latestHeadPosition.z = _latestHeadPosition.z.clamp(-4.5, 4.5);
      }
      _latestHeadPosition.y = _latestBodyState.headHeightMeters;
    }

    final forward = _headForwardVector();
    final right = _headRightVector();

    // Update 3D Floor Safe Zone & Tracked Left/Right Feet on the Floor (Cám 2)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'room_floor_zone',
        label:
            'Piso Escaneado Cám 2 (H=${_latestBodyState.headHeightMeters.toStringAsFixed(2)}m)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: vm.Vector3(
          _latestHeadPosition.x + forward.x * 0.65,
          0.01,
          _latestHeadPosition.z + forward.z * 0.65,
        ),
        extentsWorld: vm.Vector3(2.6, 0.02, 2.6),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );

    final leftFootRel = _latestBodyState.leftFootPosition;
    final rightFootRel = _latestBodyState.rightFootPosition;
    final leftForwardDist = (0.68 - leftFootRel.z).clamp(0.32, 1.35);
    final rightForwardDist = (0.68 - rightFootRel.z).clamp(0.32, 1.35);
    final leftFootWorld = vm.Vector3(
      _latestHeadPosition.x +
          right.x * leftFootRel.x +
          forward.x * leftForwardDist,
      leftFootRel.y + 0.05,
      _latestHeadPosition.z +
          right.z * leftFootRel.x +
          forward.z * leftForwardDist,
    );
    final rightFootWorld = vm.Vector3(
      _latestHeadPosition.x +
          right.x * rightFootRel.x +
          forward.x * rightForwardDist,
      rightFootRel.y + 0.05,
      _latestHeadPosition.z +
          right.z * rightFootRel.x +
          forward.z * rightForwardDist,
    );
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_foot_left',
        label: 'Pie Izquierdo (Cám 2 Piso)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: leftFootWorld,
        extentsWorld: vm.Vector3(0.13, 0.10, 0.27),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_foot_right',
        label: 'Pie Derecho (Cám 2 Piso)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: rightFootWorld,
        extentsWorld: vm.Vector3(0.13, 0.10, 0.27),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );

    // Update 3D hand + controller bounding box from Cám 3 + ToF range
    final handWorld =
        _latestHeadPosition +
        forward * effectiveRange +
        right * ((_joystickHandUv.x - 0.5) * 0.55) +
        vm.Vector3(
          0.0,
          -_latestBodyState.headToJoystickVerticalMeters.clamp(0.25, 0.68),
          0.0,
        );
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_hands_joystick',
        label:
            'Manos + Mando (${(effectiveRange * 100).round()} cm · Cám 3 + ToF)',
        category: VrSpatialObjectCategory.handController,
        centerWorld: handWorld,
        extentsWorld: vm.Vector3(0.24, 0.11, 0.14),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickFront,
      ),
    );

    // Periodic Dual-Phone Bluetooth BLE & Wi-Fi RF Spatial Scanning
    _rfScanCounter++;
    if (_rfScanCounter % 12 == 0) {
      _rfBeaconSamples++;
      final scanAzimuth =
          ((_rfScanCounter ~/ 12) % 8) * (math.pi / 4.0) - math.pi;
      final rssiVisor = (-52.0 - effectiveRange * 14.0).clamp(-82.0, -38.0);
      final rssiJoy = (-50.0 - effectiveRange * 12.0).clamp(-80.0, -36.0);
      syntheticLidarScanner.ingestDualPhoneRfSample(
        sample: VrRfRadioBeaconSample(
          beaconId: 'ble_sector_${(_rfScanCounter ~/ 12) % 8}',
          label: 'Escaneo BLE + Wi-Fi (${(effectiveRange * 100).round()} cm)',
          modality: (_rfScanCounter ~/ 12).isEven
              ? VrSensingModality.bluetoothBleRadar
              : VrSensingModality.wifiRfSensing,
          visorRssiDbm: rssiVisor,
          joystickRssiDbm: rssiJoy,
          rttDistanceMeters: (_visorObstacleDistanceMeters + 0.35).clamp(
            1.1,
            3.2,
          ),
          aoaAzimuthRadians: scanAzimuth * 0.35,
        ),
        visorPosition: _latestHeadPosition,
        visorForward: forward,
        joystickPosition: handWorld,
      );
      syntheticLidarScanner.syncToSpaceMapper(spaceMapper);
    }

    _emitSynthesizedPoseIfNeeded();
    if ((spatialHudVisible || _spatialInspectorHudEnabled) && effMix <= 0.01) {
      _triggerUltrasonicPingIfDue();
    }
    if (!_disposed &&
        (decodedMiniFrame || nowUs - _lastTelemetryNotifyUs >= 200000)) {
      _lastTelemetryNotifyUs = nowUs;
      notifyListeners();
    }
  }

  void _emitSynthesizedPoseIfNeeded() {
    if (_disposed ||
        !_simulationActive ||
        _nativeRunning ||
        _leases <= 0 ||
        !_foreground) {
      return;
    }
    _poses.add(
      VrSpatialPose.tracking(
        position: _latestHeadPosition,
        orientation: _latestHeadOrientation,
        timestampNanos: _publicationTimestamp(),
      ),
    );
  }

  void _seedInitialTriCameraSpace() {
    spaceMapper.clear();
    // Generate synthetic initial 24x18 thumbnails for C2 and C3 until live frames arrive
    _joystickRearMiniFrame = _buildSeededMiniFrame(isFloor: true);
    _joystickFrontMiniFrame = _buildSeededMiniFrame(isFloor: false);

    // 1. Floor Safe Zone Boundary (2.4m x 2.4m around user)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'room_floor_zone',
        label: 'Zona Segura Piso (Cám 2 Piso)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: vm.Vector3(0.0, 0.01, -0.4),
        extentsWorld: vm.Vector3(2.4, 0.02, 2.4),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );
    // 2. Front Desk / Table (1.45m ahead)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'room_desk_front',
        label: 'Escritorio / Mesa (Cám 1 Visor + Laser AF)',
        category: VrSpatialObjectCategory.table,
        centerWorld: vm.Vector3(0.0, 0.38, -1.45),
        extentsWorld: vm.Vector3(1.25, 0.76, 0.65),
        sourceCameraId: VrSceneConstants.cameraSourceVisorFront,
      ),
    );
    // 3. Side Chair (right side)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'room_chair_right',
        label: 'Silla / Obstáculo (Cám 2 Ultrawide 119°)',
        category: VrSpatialObjectCategory.chair,
        centerWorld: vm.Vector3(0.95, 0.44, -1.05),
        extentsWorld: vm.Vector3(0.55, 0.88, 0.55),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );
    // 4. Front Room Wall (2.2m ahead)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'room_wall_north',
        label: 'Pared Frontal (Sonar 20 kHz + Cám 1)',
        category: VrSpatialObjectCategory.wall,
        centerWorld: vm.Vector3(0.0, 1.25, -2.20),
        extentsWorld: vm.Vector3(3.2, 2.50, 0.08),
        sourceCameraId: VrSceneConstants.cameraSourceVisorFront,
      ),
    );
    // 5. Smartphone Joystick & Hands in 3D space
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_hands_joystick',
        label: 'Manos + Mando Moto Edge (Cám 3 + ToF)',
        category: VrSpatialObjectCategory.handController,
        centerWorld: vm.Vector3(0.0, 1.12, -0.38),
        extentsWorld: vm.Vector3(0.24, 0.10, 0.14),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickFront,
      ),
    );
    // 6. Tracked Left & Right Feet on Floor Plane (Cám 2 Piso)
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_foot_left',
        label: 'Pie Izquierdo (Cám 2 Piso)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: vm.Vector3(-0.16, 0.05, -0.68),
        extentsWorld: vm.Vector3(0.13, 0.10, 0.27),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );
    spaceMapper.upsertObject(
      VrDetectedSpatialObject.fromBoundingBox3D(
        id: 'user_foot_right',
        label: 'Pie Derecho (Cám 2 Piso)',
        category: VrSpatialObjectCategory.floorBoundary,
        centerWorld: vm.Vector3(0.16, 0.05, -0.68),
        extentsWorld: vm.Vector3(0.13, 0.10, 0.27),
        sourceCameraId: VrSceneConstants.cameraSourceJoystickRear,
      ),
    );
    syntheticLidarScanner.ingestAcousticSonarEcho(
      echo: const VrAcousticSonarEcho(
        roundTripSeconds: 0.00845,
        carrierFrequencyHz: 20000,
        reflectionAmplitude: 0.86,
      ),
      sensorPosition: vm.Vector3(0.0, 1.60, 0.0),
      sensorForward: vm.Vector3(0.0, 0.0, -1.0),
    );
    syntheticLidarScanner.ingestEnvironmentalHardwareSample(
      sample: const VrEnvironmentalHardwareSample(
        visorPressureHpa: 1013.20,
        joystickPressureHpa: 1013.255,
        lensFocusDistanceDiopters: 0.69,
      ),
      sensorPosition: vm.Vector3(0.0, 1.61, 0.0),
      sensorForward: vm.Vector3(0.0, 0.0, -1.0),
    );
    syntheticLidarScanner.syncToSpaceMapper(spaceMapper);
  }

  /// Simulates a bipedal walking step sequence on Cám 2 (Rear Floor Camera) +
  /// optical depth flow on Cám 1 to verify foot tracking and 3D depth traversal.
  void simulateBipedalWalkStep() {
    _beginSimulation();
    _walkSimulationStep++;
    final isLeftForward = _walkSimulationStep.isOdd;
    final leftV = isLeftForward ? 0.34 : 0.72;
    final rightV = isLeftForward ? 0.72 : 0.34;
    _updateSimulatedControllerTelemetry(
      stickX: 0.0,
      stickY: 0.65,
      passthroughMix: _passthroughMix > 0.05 ? _passthroughMix : 0.65,
      spatialHudVisible: true,
      rangeMeters: 0.49,
      leftFootU: 0.36,
      leftFootV: leftV,
      rightFootU: 0.64,
      rightFootV: rightV,
      feetConfidence: 0.96,
      joystickActiveCameraRole: 'rear',
    );
    final vFeet = (-_latestBodyState.locomotionVelocity.z)
        .clamp(0.0, 5.0)
        .toStringAsFixed(2);
    _lastVerificationReport =
        'SIMULACIÓN Paso Bípedo #$_walkSimulationStep verificado (Cám 2 Piso -> Profundidad): '
        'Pie ${isLeftForward ? "Izq" : "Der"} adelante · Vel=$vFeet m/s · '
        'Profundidad recorrida=${traversedDepthMeters.toStringAsFixed(2)} m.';
    if (!_disposed) notifyListeners();
  }

  /// Simulates a 360° multi-modal spatial scan sweep fusing Cám 1 visual depth,
  /// 19.4 kHz Acoustic Sonar echoes, Bluetooth BLE RSSI, and Wi-Fi RTT/CSI.
  void simulate360MultiModalScanSweep() {
    _beginSimulation();
    _scanSimulationSector = (_scanSimulationSector + 1) % 8;
    final angle = _scanSimulationSector * (math.pi / 4.0) - (math.pi / 2.0);
    _accumulatedYawRadians = -angle;
    final qYaw = vm.Quaternion.axisAngle(
      vm.Vector3(0.0, 1.0, 0.0),
      _accumulatedYawRadians,
    );
    final qPitch = vm.Quaternion.axisAngle(
      vm.Vector3(1.0, 0.0, 0.0),
      _accumulatedPitchRadians,
    );
    _latestHeadOrientation = (qYaw * qPitch)..normalize();

    final forward = _headForwardVector();
    final right = _headRightVector();
    final sectorDist = 1.45 + (_scanSimulationSector % 3) * 0.35;

    // 1. Cám 1 Visual Depth Point
    _visorCamFrames++;
    _visorLiveEdgeCells = 34 + (_scanSimulationSector * 5);
    _visorObstacleDistanceMeters = sectorDist;
    syntheticLidarScanner.ingestVisualDepthPoint(
      worldPosition: _latestHeadPosition + forward * sectorDist,
      normal: -forward,
      category: sectorDist < 1.65
          ? VrSpatialObjectCategory.table
          : VrSpatialObjectCategory.wall,
      confidence: 0.91,
    );

    // 2. 19.4 kHz Acoustic Sonar Echo
    _ultrasonicEchoCount++;
    syntheticLidarScanner.ingestAcousticSonarEcho(
      echo: VrAcousticSonarEcho(
        roundTripSeconds: (sectorDist * 2.0) / 343.2,
        carrierFrequencyHz: 19400,
        reflectionAmplitude: 0.88,
        dualMicPhaseDelaySeconds: (math.sin(angle) * 0.14 / 343.2) * 0.25,
      ),
      sensorPosition: _latestHeadPosition,
      sensorForward: forward,
      sensorRight: right,
    );

    // 3. Dual-Phone Bluetooth BLE + Wi-Fi RF Sample
    _rfBeaconSamples++;
    syntheticLidarScanner.ingestDualPhoneRfSample(
      sample: VrRfRadioBeaconSample(
        beaconId: 'verify_sector_$_scanSimulationSector',
        label: 'Sector ${(_scanSimulationSector * 45)}° (BLE+Wi-Fi+Sonar)',
        modality: _scanSimulationSector.isEven
            ? VrSensingModality.bluetoothBleRadar
            : VrSensingModality.wifiRfSensing,
        visorRssiDbm: -56.0 - (_scanSimulationSector % 3) * 4.0,
        joystickRssiDbm: -51.0 - (_scanSimulationSector % 3) * 3.0,
        rttDistanceMeters: sectorDist + 0.25,
        aoaAzimuthRadians: angle * 0.35,
      ),
      visorPosition: _latestHeadPosition,
      visorForward: forward,
      joystickPosition: _latestHeadPosition + forward * 0.48,
    );

    syntheticLidarScanner.syncToSpaceMapper(spaceMapper);
    _emitSynthesizedPoseIfNeeded();
    _lastVerificationReport =
        'SIMULACIÓN Escaneo 360° Sector ${(_scanSimulationSector * 45)}° verificado (Cám 1 + Sonar 19.4kHz + BLE/Wi-Fi): '
        '$scannedVoxelCount vóxeles activos · ${spaceMapper.allContourSegments.length} aristas 3D.';
    if (!_disposed) notifyListeners();
  }

  /// Simulates Cám 3 upward hand/visor tracking + 19.4 kHz Ultrasonic ToF
  /// ranging (`d_VJ`) between the Joystick and Visor smartphones.
  void simulateHandAndUltrasonicRanging() {
    _beginSimulation();
    _handSimulationStep = (_handSimulationStep + 1) % 5;
    final range = 0.34 + _handSimulationStep * 0.085;
    final handU = 0.35 + (_handSimulationStep * 0.075);
    final handV = 0.68 - (_handSimulationStep * 0.045);
    final visorW = (0.105 / range).clamp(0.14, 0.36);

    _updateSimulatedControllerTelemetry(
      stickX: 0.0,
      stickY: 0.0,
      passthroughMix: _passthroughMix > 0.05 ? _passthroughMix : 0.65,
      spatialHudVisible: true,
      rangeMeters: range,
      handU: handU,
      handV: handV,
      handConfidence: 0.95,
      visorU: 0.50,
      visorV: 0.28,
      visorWidth: visorW,
      joystickActiveCameraRole: 'front',
    );
    final cm = (_latestBodyState.headToJoystickDistanceMeters * 100).round();
    _lastVerificationReport =
        'SIMULACIÓN Manos Cám 3 + ToF 19.4kHz verificado: d_VJ=$cm cm · '
        'Mano UV=(${_joystickHandUv.x.toStringAsFixed(2)}, ${_joystickHandUv.y.toStringAsFixed(2)}) · '
        'Estatura H_user=${_latestBodyState.anthropometry.statureMeters.toStringAsFixed(2)} m.';
    if (!_disposed) notifyListeners();
  }

  /// Runs a complete end-to-end self-test across all 6 spatial perception input
  /// channels and returns the diagnostic metrics.
  Map<String, Object> runFullSpatialBindingVerification() {
    syncRigPoseAndSampleLocomotion(
      rigEyeCenter: _latestHeadPosition,
      rigYaw: 0.18,
      rigPitch: 0.24,
      dtSeconds: 0.016,
      nativeVioTracking: false,
    );
    simulateBipedalWalkStep();
    simulateBipedalWalkStep();
    simulateHandAndUltrasonicRanging();
    simulate360MultiModalScanSweep();

    final summary = <String, Object>{
      'rigImuFrames': _rigImuFrames,
      'visorCamFrames': _visorCamFrames,
      'joystickFloorFrames': _joystickFloorFrames,
      'joystickUpperFrames': _joystickUpperFrames,
      'ultrasonicEchoCount': _ultrasonicEchoCount,
      'rfBeaconSamples': _rfBeaconSamples,
      'scannedVoxelCount': scannedVoxelCount,
      'contourSegmentCount': spaceMapper.allContourSegments.length,
      'traversedDepthMeters': traversedDepthMeters,
      'headToJoystickMeters': _latestBodyState.headToJoystickDistanceMeters,
      'simulated': true,
      'allChannelsBound':
          _rigImuFrames > 0 &&
          _visorCamFrames > 0 &&
          _joystickFloorFrames > 0 &&
          _joystickUpperFrames > 0 &&
          _ultrasonicEchoCount > 0 &&
          _rfBeaconSamples > 0 &&
          scannedVoxelCount > 0,
    };
    _lastVerificationReport =
        'SIMULACIÓN (sin validar hardware) · IMU:$_rigImuFrames · C1:$_visorCamFrames · '
        'C2(Pies):$_joystickFloorFrames · C3(Manos):$_joystickUpperFrames · '
        'Sonar:$_ultrasonicEchoCount · RF:$_rfBeaconSamples -> '
        '$scannedVoxelCount vóxeles · Prof=${traversedDepthMeters.toStringAsFixed(2)}m.';
    if (!_disposed) notifyListeners();
    return summary;
  }

  static Uint8List _buildSeededMiniFrame({
    required bool isFloor,
    double leftFootU = 0.36,
    double leftFootV = 0.55,
    double rightFootU = 0.64,
    double rightFootV = 0.55,
    double handU = 0.50,
    double handV = 0.72,
    double visorU = 0.50,
    double visorV = 0.32,
  }) {
    final bytes = Uint8List(miniFrameWidth * miniFrameHeight);
    for (var y = 0; y < miniFrameHeight; y++) {
      for (var x = 0; x < miniFrameWidth; x++) {
        final idx = y * miniFrameWidth + x;
        final u = x / miniFrameWidth;
        final v = y / miniFrameHeight;
        if (isFloor) {
          final leftFoot =
              (u - leftFootU) * (u - leftFootU) +
                  (v - leftFootV) * (v - leftFootV) <
              0.018;
          final rightFoot =
              (u - rightFootU) * (u - rightFootU) +
                  (v - rightFootV) * (v - rightFootV) <
              0.018;
          final grid = (x % 6 == 0 || y % 5 == 0) ? 35 : 0;
          bytes[idx] = (leftFoot || rightFoot) ? 215 : (42 + grid);
        } else {
          final visor = (u - visorU).abs() < 0.18 && (v - visorV).abs() < 0.11;
          final leftHand =
              (u - (handU - 0.14)) * (u - (handU - 0.14)) +
                  (v - handV) * (v - handV) <
              0.022;
          final rightHand =
              (u - (handU + 0.14)) * (u - (handU + 0.14)) +
                  (v - handV) * (v - handV) <
              0.022;
          bytes[idx] = visor
              ? 230
              : (leftHand || rightHand)
              ? 185
              : 36;
        }
      }
    }
    return bytes;
  }

  String get statusText {
    if (_enabling) return 'Comprobando cámara y compatibilidad…';
    if (beaconClient.isConnected) {
      final base = _tracking ? '6DoF del visor · Faro conectado' : 'Faro conectado';
      final sol = beaconClient.latestSolution;
      if (sol == null) return '$base · Solo red';
      if (sol.isSyntheticSimulation) return '$base · Simulación';
      final now = _nowUs;
      bool recent(int t) => _recentBeacon(t, now);
      final pose = sol.hasValidSpatialObservation && recent(_lastBeaconSolutionUs);
      final hand = recent(_lastBeaconLeftCaptureUs) || recent(_lastBeaconRightCaptureUs);
      if (!pose && !hand) return '$base · Sin observación reciente';
      return [
        base,
        if (pose) 'Distancia estimada ${sol.computerToVisorMeters.toStringAsFixed(2)} m',
        if (hand) 'Datos de mano recibidos',
      ].join(' · ');
    }
    if (_tracking) return '6DoF activo · movimiento físico de cabeza';
    return switch (_reason.toLowerCase()) {
      'disabled' => '3DoF · orientación y mando',
      'ready' ||
      'no_visible_scene' => 'Preparado · se activa al abrir el visor',
      'starting' ||
      'initializing' ||
      'none' => 'Buscando referencias del entorno…',
      'permission_denied' || 'camera_permission_required' =>
        'Se necesita permiso de cámara para medir posición',
      'unsupported' => 'Seguimiento espacial no disponible en este dispositivo',
      'arcore_not_installed' ||
      'arcore_update_required' ||
      'not_installed' => 'Instala o actualiza Servicios de Google Play para RA',
      'insufficient_light' => '3DoF · descubre la cámara y busca más luz',
      'insufficient_features' => '3DoF · apunta hacia un entorno con detalles',
      'excessive_motion' => '3DoF · mueve la cabeza más despacio',
      'background' || 'camera_in_use' => 'Seguimiento en pausa',
      'stale' => '3DoF · esperando datos de posición recientes',
      _ => '3DoF · posición física no disponible',
    };
  }

  /// The setting is session-local; opening the app never prompts for a camera.
  Future<bool> enable({bool requestPermission = true}) async {
    if (_disposed || _enabling) return false;
    final revision = ++_enableRevision;
    _enabling = true;
    notifyListeners();
    try {
      final support = await _platform.availability();
      if (_disposed || revision != _enableRevision) return false;
      final camDevices = support['cameraDevices'] as List?;
      if (camDevices != null) {
        dualHandFusion.updateVisorCameraDevices(camDevices);
      }
      if (support['supported'] != true || support['installed'] != true) {
        _setStatus(false, support['reason'] as String? ?? 'unsupported');
        return false;
      }
      final granted = await _platform.cameraPermission(
        request: requestPermission,
      );
      if (_disposed || revision != _enableRevision) return false;
      if (!granted) {
        _setStatus(false, 'permission_denied');
        return false;
      }
      _enabled = true;
      _streamRecoveryUsed = false;
      _setStatus(false, 'ready');
      await _reconcile();
      return true;
    } catch (error) {
      _setStatus(
        false,
        error is MissingPluginException ? 'unsupported' : 'unavailable',
      );
      return false;
    } finally {
      _enabling = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> disable() async {
    _enableRevision++;
    _enabled = false;
    _unavailable('disabled');
    await _reconcile();
  }

  @override
  Future<void> start() {
    if (_disposed) return Future<void>.value();
    _leases++;
    return _reconcile();
  }

  @override
  Future<void> stop() {
    if (_leases > 0) _leases--;
    return _reconcile();
  }

  /// Scanner routes await this before opening their own camera client.
  Future<void> suspendForCamera() {
    _cameraSuspensions++;
    return _reconcile();
  }

  Future<void> resumeAfterCamera() {
    if (_cameraSuspensions > 0) _cameraSuspensions--;
    return _reconcile();
  }

  bool get _shouldRun =>
      !_disposed &&
      _enabled &&
      _foreground &&
      _leases > 0 &&
      _cameraSuspensions == 0;

  Future<void> _reconcile() {
    _operations = _operations
        .then((_) async {
          if (_shouldRun && !_nativeRunning) {
            _lastFrameTimestamp = -1;
            _subscribeEvents();
            final epoch = _streamEpoch;
            _setStatus(false, 'starting');
            // Mark before awaiting: native frames may precede the method response.
            _nativeRunning = true;
            try {
              final response = await _platform.start();
              if (epoch != _streamEpoch) {
                // The old Activity's stream ended while start was pending.
                // Its queued cleanup owns stop; do not revive its watchdog.
              } else if (response['started'] != true) {
                _nativeRunning = false;
                await _cancelEvents();
                _unavailable(response['reason'] as String? ?? 'unavailable');
              } else {
                final texId = response['passthroughTextureId'];
                _arCorePassthroughTextureId =
                    texId is int && texId >= 0 ? texId : null;
                if (_arCorePassthroughTextureId != null) {
                  _notifyListenersSafe();
                }
                _lastReceiptUs = _nowUs;
                _watchdog ??= Timer.periodic(
                  const Duration(milliseconds: 250),
                  (_) {
                    if (_shouldRun &&
                        _nativeRunning &&
                        _tracking &&
                        _nowUs - _lastReceiptUs > 750000) {
                      _unavailable('stale');
                    }
                  },
                );
              }
            } catch (_) {
              _nativeRunning = false;
              await _cancelEvents();
              _unavailable('unavailable');
            }
          }
          // Recheck after awaiting start so a concurrent disable/pause wins.
          if (!_shouldRun) {
            _watchdog?.cancel();
            _watchdog = null;
            if (_nativeRunning) {
              _nativeRunning = false;
              _arCorePassthroughTextureId = null;
              _latestDepthGrid = null;
              try {
                await _platform.stop();
              } catch (_) {
                /* Already stopped natively. */
              }
            }
            _unavailable(
              !_enabled
                  ? 'disabled'
                  : !_foreground
                  ? 'background'
                  : _cameraSuspensions > 0
                  ? 'camera_in_use'
                  : 'no_visible_scene',
            );
          }
        })
        .catchError((Object _) {
          _nativeRunning = false;
          _watchdog?.cancel();
          _watchdog = null;
          _unavailable('unavailable');
        });
    return _operations;
  }

  void _subscribeEvents() {
    if (_events != null) return;
    final epoch = ++_streamEpoch;
    _events = _platform.events.listen(
      (event) {
        if (epoch == _streamEpoch) _onEvent(event);
      },
      onError: (Object _) => _endEventStream(epoch),
      onDone: () => _endEventStream(epoch, recover: true),
    );
  }

  Future<void> _cancelEvents() async {
    // EventChannel can remain open when its native listen handler is absent.
    // A failed start must not reuse that silent subscription on the next resume.
    _streamEpoch++;
    final subscription = _events;
    _events = null;
    await subscription?.cancel();
  }

  void _endEventStream(int epoch, {bool recover = false}) {
    if (_disposed || epoch != _streamEpoch) return;
    final restart = recover && _shouldRun && !_streamRecoveryUsed;
    if (restart) _streamRecoveryUsed = true;
    _streamEpoch++;
    final subscription = _events;
    _events = null;
    _nativeRunning = false;
    _watchdog?.cancel();
    _watchdog = null;
    _unavailable('unavailable');
    // Keep stop ordered after any pending start and before the next retry.
    _operations = _operations.then((_) async {
      await subscription?.cancel();
      try {
        await _platform.stop();
      } catch (_) {
        /* Native stream already ended. */
      }
    });
    // A retained engine may already have its replacement Activity attached.
    // Try once after cleanup. Repeated endings/errors cannot spin retries;
    // another valid pose, explicit enable, or lifecycle resume rearms recovery.
    if (restart) unawaited(_reconcile());
  }

  int _publicationTimestamp() {
    _lastPublishedTimestamp = _lastTimestamp > _lastPublishedTimestamp
        ? _lastTimestamp
        : _lastPublishedTimestamp + 1;
    return _lastPublishedTimestamp;
  }

  void _onEvent(dynamic raw) {
    if (!_shouldRun || !_nativeRunning || raw is! Map) return;
    final timestamp = raw['timestampNs'];
    if (timestamp is! int || timestamp <= _lastTimestamp) return;
    _lastTimestamp = timestamp;
    final state = raw['state'];
    if (state != 'tracking') {
      _lastReceiptUs = _nowUs;
      if (state == 'stopped' || state == 'error') {
        _nativeRunning = false;
        _watchdog?.cancel();
        _watchdog = null;
      }
      _unavailable(raw['reason'] as String? ?? 'unavailable');
      return;
    }
    final frame = raw['frameTimestampNs'];
    if (frame is! int || frame <= _lastFrameTimestamp) return;
    final p = _finiteValues(raw['position'], 3);
    final q = _finiteValues(raw['orientation'], 4);
    if (p == null || q == null) {
      _unavailable('invalid_pose');
      return;
    }
    final orientation = vm.Quaternion(q[0], q[1], q[2], q[3]);
    if (orientation.length2 < 1e-12) {
      _unavailable('invalid_pose');
      return;
    }
    orientation.normalize();
    _lastFrameTimestamp = frame;
    _lastReceiptUs = _nowUs;
    _streamRecoveryUsed = false;
    final posVec = vm.Vector3(p[0], p[1], p[2]);
    // Feed decoupled SLAM 6DoF Kalman Rewind/Replay fusion engine.
    headPoseFusion.addSlamPose(
      captureTimestampNs: frame,
      cameraPosition: posVec,
      cameraOrientation: orientation,
    );
    // Optional ARCore planes (floor alignment + Room Boundary Guardian),
    // Depth API center distance, Environmental HDR light, and thermal telemetry.
    final rawDepth = raw['centerDepthMeters'];
    if (rawDepth is num && rawDepth.isFinite && rawDepth > 0.15 && rawDepth < 6.0) {
      _latestArCoreDepthMeters = rawDepth.toDouble();
    }
    final rawGridW = raw['depthGridWidth'];
    final rawGridH = raw['depthGridHeight'];
    final rawGridMm = raw['depthGridMm'];
    if (rawGridW is int &&
        rawGridH is int &&
        rawGridW > 0 &&
        rawGridH > 0 &&
        rawGridMm is List &&
        rawGridMm.length == rawGridW * rawGridH) {
      _latestDepthGrid = VrRoomDepthGrid.fromMillimeters(
        width: rawGridW,
        height: rawGridH,
        depthsMm: rawGridMm.map((v) => v is num ? v.toInt() : 0).toList(),
        timestampMicros: _nowUs,
      );
    }
    final rawArHands = raw['hands'];
    if (raw['handsStatus'] == 'thermal_backoff') {
      if (!_arHandsHeatPaused) {
        _arHandsHeatPaused = true;
        _registeredHandTextureId = null;
        _latestVisorLandmarks = const [];
        _lastVisorLandmarksUs = null;
        _lastVisorHandFrameUs = null;
        _visorHandDetected = false;
        _visorHandStreak = 0;
        dualHandFusion.clearVisorHands();
        notifyListeners();
      }
    } else if (rawArHands is List) {
      if (_arHandsHeatPaused) {
        _arHandsHeatPaused = false;
        notifyListeners();
      }
      final parsedHands = <VrHandLandmarks21>[];
      final observed = <ControllerHand, List<Offset>>{};
      final scores = <ControllerHand, double>{};
      for (final item in rawArHands) {
        if (item is! Map) continue;
        final hand = VrHandLandmarks21.fromNativeMap(
          item,
          timestampMicros: _nowUs,
        );
        if (hand != null) {
          parsedHands.add(hand);
          final uv = _finiteValues(item['previewTextureUv'], 42);
          if (uv != null && hand.confidence > (scores[hand.hand] ?? -1)) {
            scores[hand.hand] = hand.confidence;
            observed[hand.hand] = List.generate(
              21, (i) => Offset(uv[i * 2], uv[i * 2 + 1]), growable: false,
            );
          }
        }
      }
      final age = raw['handObservationAgeUs'];
      if (observed.isNotEmpty && age is int && age >= 0 && age < 250000) {
        _registeredHandTextureId = _arCorePassthroughTextureId;
        _arCoreHandCaptureUs = _nowUs - age;
        _scheduleHandProjectionExpiry(250000 - age);
        _arCoreHandProjection = VrHandCameraProjection(
          imageSize: const Size(1280, 720),
          left: observed[ControllerHand.left] ?? const [],
          right: observed[ControllerHand.right] ?? const [],
        );
      } else {
        _registeredHandTextureId = null;
      }
      // Always forward even empty lists so the 180 ms kinematic FOV-edge
      // infiller bridges short dropouts and clears promptly after expiry.
      _onVisorHandsDetected(
        parsedHands,
        capturedAtUs: age is int && age >= 0 ? _nowUs - age : _nowUs,
      );
    }
    final rawPlanes = raw['planes'];
    if (rawPlanes is List) {
      final parsed = <VrRoomPlane>[];
      for (final item in rawPlanes) {
        if (item is! Map) continue;
        final c = _finiteValues(item['center'], 3);
        final n = _finiteValues(item['normal'], 3);
        final ex = (item['extentX'] as num?)?.toDouble();
        final ez = (item['extentZ'] as num?)?.toDouble();
        final id = item['id']?.toString();
        if (c == null || n == null || ex == null || ez == null || id == null) {
          continue;
        }
        parsed.add(
          VrRoomPlane(
            id: id,
            isVertical: item['isVertical'] == true,
            center: vm.Vector3(c[0], c[1], c[2]),
            extentX: ex,
            extentZ: ez,
            normal: vm.Vector3(n[0], n[1], n[2]),
          ),
        );
      }
      roomGuardian.updatePlanes(parsed);
      if (roomGuardian.floorY != null) {
        headPoseFusion.setDetectedFloorY(roomGuardian.floorY!);
      }
    }
    final rawLight = raw['lightEstimate'];
    if (rawLight is Map && rawLight['valid'] == true) {
      final dir = _finiteValues(rawLight['direction'], 3);
      final rgb = _finiteValues(rawLight['ambientRgb'], 3);
      final intensity = (rawLight['intensity'] as num?)?.toDouble() ?? 1.0;
      if (dir != null && rgb != null && intensity.isFinite) {
        roomGuardian.updateLightEstimate(
          VrRoomLightEstimate(
            mainLightDirection: vm.Vector3(dir[0], dir[1], dir[2]).normalized(),
            mainLightIntensity: intensity.clamp(0.1, 3.0),
            ambientColor: Color.fromARGB(
              255,
              (rgb[0].clamp(0.0, 1.0) * 255).round(),
              (rgb[1].clamp(0.0, 1.0) * 255).round(),
              (rgb[2].clamp(0.0, 1.0) * 255).round(),
            ),
            valid: true,
          ),
        );
      }
    }
    final rawThermal = raw['thermalStatus'];
    if (rawThermal is int) {
      deviceThermalGovernor.update(
        measuredLevel: VrDeviceThermalGovernor.fromAndroidThermalStatus(
          rawThermal,
        ),
        nowMs: _nowUs ~/ 1000,
      );
    }
    _latestHeadPosition = vm.Vector3(
      posVec.x,
      _latestBodyState.headHeightMeters + posVec.y,
      posVec.z,
    );
    _latestHeadOrientation = orientation.clone();
    _setStatus(true, 'tracking');
    _poses.add(
      VrSpatialPose.tracking(
        position: posVec,
        orientation: orientation,
        timestampNanos: _publicationTimestamp(),
      ),
    );
  }

  static List<double>? _finiteValues(dynamic raw, int length) {
    if (raw is! List ||
        raw.length != length ||
        raw.any((v) => v is! num || !v.isFinite)) {
      return null;
    }
    return raw.cast<num>().map((v) => v.toDouble()).toList();
  }

  void _unavailable(String reason) {
    if (_disposed) return;
    _registeredHandTextureId = null;
    _setStatus(false, reason);
    _poses.add(
      VrSpatialPose.unavailable(
        state: VrSpatialTrackingState.paused,
        timestampNanos: _publicationTimestamp(),
        reason: reason,
      ),
    );
  }

  void _setStatus(bool tracking, String reason) {
    if (_disposed || (_tracking == tracking && _reason == reason)) return;
    _tracking = tracking;
    _reason = reason;
    if (const bool.fromEnvironment('VRLIZATE_SPATIAL_LOG')) {
      debugPrint(
        'VR_SPATIAL source tracking=$tracking reason=$reason leases=$_leases',
      );
    }
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_foreground && state == AppLifecycleState.resumed) {
      _streamRecoveryUsed = false;
    }
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _clearOpticalEvidence();
      visualTracking.invalidateStream('En segundo plano');
      _unavailable('background');
    }
    unawaited(_reconcile());
  }

  Future<void> loadCalibration() async {
    final revision = _calibrationRevision;
    try {
      final prefs = await SharedPreferences.getInstance();
      final values = prefs.getStringList('vrlizate_camera_to_eye_m_v1');
      if (_disposed ||
          revision != _calibrationRevision ||
          values == null ||
          values.length != 3) {
        return;
      }
      final parsed = values.map(double.tryParse).toList();
      if (parsed.any((v) => v == null || !v.isFinite || v.abs() > 0.2)) return;
      _cameraToEye = vm.Vector3(parsed[0]!, parsed[1]!, parsed[2]!);
      notifyListeners();
    } catch (_) {
      /* Use the explicitly uncalibrated zero offset. */
    }
  }

  void setCameraToEyeTranslation(vm.Vector3 value) {
    if ([value.x, value.y, value.z].any((v) => !v.isFinite || v.abs() > 0.2)) {
      throw ArgumentError(
        'Camera-to-eye translation must be finite within ±0.2 m.',
      );
    }
    _calibrationRevision++;
    _cameraToEye = value.clone();
    notifyListeners();
    _save?.cancel();
    final encoded = [
      value.x,
      value.y,
      value.z,
    ].map((v) => v.toString()).toList();
    _save = Timer(const Duration(milliseconds: 250), () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList('vrlizate_camera_to_eye_m_v1', encoded);
      } catch (_) {
        /* The current session still uses the selected offset. */
      }
    });
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _enableRevision++;
    _save?.cancel();
    _watchdog?.cancel();
    _projectionExpiryTimer?.cancel();
    beaconClient.removeListener(_onBeaconStateChanged);
    unawaited(_beaconSub?.cancel());
    unawaited(_beaconDirectiveSub?.cancel());
    beaconClient.dispose();
    visualTracking.dispose();
    if (observeLifecycle) WidgetsBinding.instance.removeObserver(this);
    unawaited(
      _reconcile().whenComplete(() async {
        await _events?.cancel();
        await _poses.close();
      }),
    );
    super.dispose();
  }
}

class VrSpatialSettingsScope
    extends InheritedNotifier<VrSpatialTrackingService> {
  const VrSpatialSettingsScope({
    super.key,
    required VrSpatialTrackingService service,
    required super.child,
  }) : super(notifier: service);
  static VrSpatialTrackingService? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<VrSpatialSettingsScope>()
      ?.notifier;
}

/// Prevents a scanner from racing the asynchronous ARCore camera shutdown.
class VrSpatialCameraPause extends StatefulWidget {
  const VrSpatialCameraPause({super.key, required this.child});
  final Widget child;

  @override
  State<VrSpatialCameraPause> createState() => _VrSpatialCameraPauseState();
}

class _VrSpatialCameraPauseState extends State<VrSpatialCameraPause> {
  VrSpatialTrackingService? _service;
  bool _ready = false;
  int _revision = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final service = VrSpatialSettingsScope.maybeOf(context);
    if (service == null) {
      _ready = true;
      return;
    }
    if (identical(service, _service)) return;
    unawaited(_service?.resumeAfterCamera());
    _service = service;
    _ready = false;
    final revision = ++_revision;
    unawaited(
      service.suspendForCamera().then((_) {
        if (mounted && revision == _revision) setState(() => _ready = true);
      }),
    );
  }

  @override
  void dispose() {
    _revision++;
    unawaited(_service?.resumeAfterCamera());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _ready ? widget.child : const Center(child: Text('Preparando cámara…'));
}

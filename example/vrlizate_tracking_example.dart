import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

/// Escenario 1: Codificar y validar una etiqueta fiducial milimétrica de
/// Estación Faro (`vrlizate://tag?node=visor&mm=48`).
void scenarioFiducialTagCodec() {
  const visorTag = VrFiducialTagSpec(
    node: VrFiducialNodeKind.visor,
    markerSizeMm: 48.0,
  );
  final uri = visorTag.toUri().toString();
  final parsed = VrFiducialTagSpec.tryParse(uri);

  assert(parsed != null);
  final spec = parsed!;
  assert(spec.node == VrFiducialNodeKind.visor);
  assert((spec.markerSizeMeters - 0.048).abs() < 1e-6);
  debugPrint('[1] Etiqueta fiducial: $uri -> ${spec.markerSizeMm} mm');
}

/// Escenario 2: Resolver pose métrica 6DoF (PnP por homografía + calibración
/// pinhole) a partir de las 4 esquinas observadas de un marcador cuadrado.
void scenarioOpticalPnp6DoFPose() {
  const calibration = VrMarkerFrameCalibration(
    fx: 900.0,
    fy: 900.0,
    cx: 640.0,
    cy: 360.0,
    verifiedForFrame: true,
  );

  // Marcador de 10 cm situado a 1.0 m frente a la cámara (Z = 1.0 m).
  const half = 0.05;
  final worldCorners = [
    vm.Vector3(-half, -half, 1.0), // Top-Left
    vm.Vector3(half, -half, 1.0), // Top-Right
    vm.Vector3(half, half, 1.0), // Bottom-Right
    vm.Vector3(-half, half, 1.0), // Bottom-Left
  ];
  final imageCorners = worldCorners.map(calibration.project).toList();

  const solver = VrVisualMarkerPoseSolver();
  final pose = solver.solve(
    corners: imageCorners,
    markerWidthMeters: 0.10,
    markerHeightMeters: 0.10,
    calibration: calibration,
  );

  assert(pose.metricPoseReady && pose.allCornersInFront);
  assert((pose.translationMeters.z - 1.0).abs() < 0.02);
  debugPrint(
    '[2] Pose PnP 6DoF resuelta: Z=${pose.translationMeters.z.toStringAsFixed(3)} m, '
    'RMS=${pose.reprojectionRmsPixels.toStringAsFixed(3)} px, '
    'metricReady=${pose.metricPoseReady}',
  );
}

/// Escenario 3: Validar una observación normalizada de marcador planar para Estación Faro.
void scenarioBeaconMarkerObservation() {
  const observation = VrFiducialMarkerObservation(
    payload: 'vrlizate://tag?node=joystick&mm=42',
    node: VrFiducialNodeKind.joystick,
    markerSizeMeters: 0.042,
    corners: [
      VrDesktopKeypoint2D(0.42, 0.42),
      VrDesktopKeypoint2D(0.58, 0.42),
      VrDesktopKeypoint2D(0.58, 0.58),
      VrDesktopKeypoint2D(0.42, 0.58),
    ],
  );

  assert(observation.isValid);
  debugPrint(
    '[3] Observación válida para nodo "${observation.node.wireName}" '
    '(${(observation.markerSizeMeters * 1000).round()} mm)',
  );
}

void main() {
  scenarioFiducialTagCodec();
  scenarioOpticalPnp6DoFPose();
  scenarioBeaconMarkerObservation();
}

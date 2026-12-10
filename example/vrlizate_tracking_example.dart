import 'package:vrlizate_tracking/vrlizate_tracking.dart';

/// Minimal example inspecting a 4-corner planar fiducial observation used by
/// Estacion Faro 6-DoF PnP tracking.
VrFiducialMarkerObservation buildSampleObservation() {
  return const VrFiducialMarkerObservation(
    payload: 'vrlizate://tag?node=visor&mm=48',
    node: VrFiducialNodeKind.visor,
    markerSizeMeters: 0.048,
    corners: [
      VrDesktopKeypoint2D(0.42, 0.42),
      VrDesktopKeypoint2D(0.58, 0.42),
      VrDesktopKeypoint2D(0.58, 0.58),
      VrDesktopKeypoint2D(0.42, 0.58),
    ],
  );
}

void main() {
  final observation = buildSampleObservation();
  assert(observation.isValid);
}

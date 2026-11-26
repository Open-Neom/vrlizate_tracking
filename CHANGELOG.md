## 1.0.0

- Initial public VRlizate SDK v1.0 release of `vrlizate_tracking`.
- Extracted Estación Faro 3-device coordinator (`beacon/*`), 6DoF optical fiducial PnP & multi-camera passthrough (`session/*`), `VrDeviceProfiler`, and spatial inspector UI/constants into a standalone SDK module with unit and widget test suites.
- Added unified ARCore 6DoF SLAM + hardware Passthrough texture + zero-copy 30 Hz MediaPipe 21-point hand pipeline + Depth Occlusion Grid (`VrSpatialTrackingService`), Fisheye/Standard FOV verification, Room Guardian, and live Air Paint state.
- Added **Monado-Mercury** anatomical kinematic solver, **HaWoR** world-space head-motion decoupler & 180 ms dropout infiller (with empty-hand ARCore triggers and pinch decay), per-hand ARCore metric depth fusion, and clean single One-Euro filtering (`reset()` clears kinematic history).
- Added true 3-camera hand, 4-finger pinch, posture/ademán, and compact eMudra (`C3` Joystick + `C_PC` Desktop Faro + Visor `worldLandmarks21`) fusion in `VrDualDeviceHandFusionEngine`.

# vrlizate_tracking

![Arquitectura de vrlizate_tracking](doc/overview.png)

Seguimiento espacial **6DoF** óptico por marcadores fiduciales (PnP), **Estación Faro** de 3 nodos (PC/Mac + Smartphone Visor + Smartphone Mando), realidad mixta con passthrough ARCore/ARKit, cinemática anatómica de manos (Monado-Mercury + HaWoR 180 ms), fusión tri-cámara y perfilador de dispositivo (`VrDeviceProfiler`) para el **VRlizate SDK** (`v1.0.0`).

> Versión actual: **1.0.0**. Consulta [CHANGELOG.md](CHANGELOG.md). Convierte dispositivos cotidianos en un ecosistema espacial escalable **1D → 2D → 3D**.

---

## ¿Qué resuelve y cuándo usarlo?

- **6DoF métrico en smartphones sin sensores dedicados (`VrVisualMarkerPoseSolver`):** calcula posición y orientación 3D en milímetros a partir de marcadores fiduciales planos usando homografía + refinamiento Gauss-Newton PnP y filtro One-Euro en Pure Dart.
- **Estación Faro 3D en casa (`VrDesktopBeaconStation` / `VrDesktopBeaconClient`):** usa una laptop o PC con webcam como tercer nodo óptico y relevador LAN por UDP autenticado (`VRB1`), desbloqueando seguimiento 6DoF de cuerpo y manos.
- **Realidad Mixta y fusión tri-cámara (`VrSpatialTrackingService`, `VrDualDeviceHandFusionEngine`):** une VIO/SLAM del visor, cámara del segundo teléfono y Estación Faro para mantener seguimiento continuo de manos y vMudras.
- **Calidad automática por hardware (`VrDeviceProfiler`):** recomienda presets gráficos y monitorea capacidades del equipo (tasa de refresco, banda Wi-Fi y presupuesto de cámara).

---

## Instalación

```yaml
dependencies:
  vrlizate_tracking: ^1.0.0
  vector_math: ^2.1.4
```

---

## Ejemplos de implementación

Consulta los 3 escenarios verificables en [example/vrlizate_tracking_example.dart](example/vrlizate_tracking_example.dart).

### 1. Generar y leer etiquetas fiduciales milimétricas (`VrFiducialTagSpec`)

```dart
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

const visorTag = VrFiducialTagSpec(
  node: VrFiducialNodeKind.visor,
  markerSizeMm: 48.0,
);
final qrPayload = visorTag.toUri().toString(); // vrlizate://tag?node=visor&mm=48
final decoded = VrFiducialTagSpec.tryParse(qrPayload);
```

### 2. Resolver pose 6DoF métrica por PnP óptico (`VrVisualMarkerPoseSolver`)

```dart
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate_tracking/vrlizate_tracking.dart';

const calibration = VrMarkerFrameCalibration(
  fx: 900.0, fy: 900.0, cx: 640.0, cy: 360.0,
  verifiedForFrame: true,
);
const solver = VrVisualMarkerPoseSolver();
final pose = solver.solve(
  corners: detectedImageCorners, // TL, TR, BR, BL en píxeles
  markerWidthMeters: 0.10,
  markerHeightMeters: 0.10,
  calibration: calibration,
);
if (pose.metricPoseReady) {
  print('Distancia real: ${pose.translationMeters.z.toStringAsFixed(3)} m');
}
```

### 3. Iniciar Estación Faro física (sin asistencia sintética)

```dart
final station = VrDesktopBeaconStation();
station.setSyntheticAssistEnabled(false); // Obligatorio para estación física real
// Arranca red LAN primero (relevo inmediato del mando) y activa la webcam aparte:
await station.start(enableWebcam: false);
```

---

## Contrato de plataforma, canales nativos y sensores

`vrlizate_tracking` no empaqueta motores nativos ARCore, ARKit ni Apple Vision propios; cada subsistema declara su contrato y degradación limpia:

| Subsistema | Puntos de entrada | Contrato de runtime / plugin | Comportamiento en host standalone |
| --- | --- | --- | --- |
| **PnP óptico y matemática multi-vista** | `VrVisualMarkerPoseSolver`, `VrFiducialTagCodec`, `VrTriNodeDepthSolver`, `VrVMudraEngine` | Pure Dart | Corre en cualquier isolate Dart/Flutter con intrínsecos calibrados. |
| **Transporte LAN Estación Faro** | `VrDesktopBeaconStation`, `VrDesktopBeaconClient` | `dart:io` (`RawDatagramSocket`, `HttpServer`) | Android, iOS, macOS, Windows y Linux (**no** Flutter Web). |
| **Presupuesto de cámara Android** | `camera` + `camera_android_camerax` (`vrlizate/camera_analysis_budget`) | Incluido en `dependencyPackages` del SDK | Controla admisión de frames en Android. |
| **Puente VIO / SLAM 6DoF** | `VrSpatialTrackingService` (`vrlizate/spatial_tracking`) | Puente nativo ARCore/ARKit del host o `VrSpatialTrackingPlatform` | Atrapa `MissingPluginException`, reporta `'unavailable'` y nunca promueve heurísticas sin calibrar a 6DoF físico. |
| **Sonar ultrasónico TW-ToF** | `VrSpatialTrackingService` (`vrlizate/ultrasonic_sonar`) | Canal nativo de audio chirp del host | Marca sonar no disponible tras timeout de 2 s y continúa normal. |
| **Visión y voz en escritorio** | `MethodChannelVrDesktopVisionPlatform`, `MethodChannelVrDesktopVoicePlatform` | Runner desktop (p. ej. macOS `AVCaptureSession` + `Vision`) | `isSupported()` retorna `false` limpiamente si no está enlazado. |
| **Perfilador de dispositivo** | `VrDeviceProfiler` (`vrlizate/device_capabilities`) | Canal Android opcional | Cae al perfil conservador `medium` tras 900 ms. |
| **Generadores sintéticos** | `VrSyntheticDesktopVisionGenerator` | Fixtures deterministas Pure Dart | Solo para pruebas headless e inspectores UI — nunca para certificar tracking físico. |

---

## Protocolo de manos en Estación Faro y compatibilidad `VRB1`

- En una estación física usa `setSyntheticAssistEnabled(false)` y arranca con `enableWebcam: false` para habilitar primero el relevo de red del joystick; la cámara desktop se activa por separado.
- En modo autónomo la estación requiere dos frames recientes y distintos con ambas muñecas, postura de índice resuelta y confianza `>= 0.58` antes de pedir al mando pausar su propia cámara.
- El visor rechaza entradas de dedo con antigüedad `>= 250 ms`. Los paquetes `VRB1` mantienen **140 bytes** (o **157 bytes** extendidos cuando el visor envía `handClockUs` autenticado y existen observaciones físicas nuevas de muñeca, protegidos por la misma etiqueta de autenticación).

---

## Verificación

```sh
flutter analyze
flutter test
flutter test test/vr_faro_hand_contract_test.dart test/vr_beacon_session_start_test.dart
```

## Licencia

Apache License 2.0 — consulta [LICENSE](LICENSE).

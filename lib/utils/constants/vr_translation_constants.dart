import 'package:sint/sint.dart';
import 'package:vrlizate_commons/vrlizate_commons.dart';

class VrTranslationConstants {
  static const String viewer360Title = 'Video 360 Plugin example app';
  static const String chromeVrTitle = 'Chrome VR Experimental';
  static const String vrHeadsetMode = 'vrHeadsetMode';

  // Tri-Camera & Spatial Perception Inspector Strings
  static const String triCameraInspectorTitle =
      'Cámaras y sensado · dos dispositivos';
  static const String badgeCam2FloorTitle = 'MANDO · LENTE TRASERA';
  static const String badgeCam3HandsTitle = 'MANDO · LENTE FRONTAL';
  static const String badgeCam1VisorTitle = 'VISOR · CÁMARA FÍSICA';
  static const String cam1StreamTitle = 'Vista óptica y resúmenes de análisis';
  static const String badgeCam2StreamTitle = 'MANDO · TRASERA';
  static const String cam2StreamTitle =
      'Luminancia resumida · análisis 2D experimental';
  static const String badgeCam3StreamTitle = 'MANDO · FRONTAL';
  static const String cam3StreamTitle =
      'Una lente cada vez · sin profundidad medida';
  static const String hideLiveCameraBtnLabel = 'Ocultar cámara del visor';
  static const String showLiveCameraBtnLabel = 'Vista cámara visor';
  static const String lensBackLabel = 'Trasera';
  static const String lensFrontLabel = 'Frontal';
  static const String stereoHudSwitchTitle =
      'Mostrar estado del sensado en ambos ojos';
  static const String stereoHudSwitchSubtitle =
      'Muestra cámaras recibidas y estado VIO; los esquemas de prueba se identifican como simulación.';
  static const String passthroughCurtainTitle = 'Mezcla de vista de cámara';
  static const String quickMix0Label = '0% Mundo VR';
  static const String quickMix35Label = '35% Cámara';
  static const String quickMix65Label = '65% Híbrido';
  static const String quickMix100Label = '100% Vista de cámara';
  static const String statureCalibrationTitle =
      'Calibración de Estatura (H_user)';
  static const String liveMathSectionTitle =
      'Parámetros y estimaciones del avatar:';
  static const String verificationSectionTitle =
      'Simulación de conexiones · datos sintéticos';
  static const String verifyBipedalWalkLabel = 'Simular paso';
  static const String verify360ScanLabel = 'Simular puntos 3D';
  static const String verifyHandTofLabel = 'Simular mano y distancia';
  static const String verifyAllChannelsLabel = 'Simular todos los canales';
  static const String stereoHudInspectorIdleHeader =
      'ESTADO DE CÁMARAS Y SENSADO';
  static const String miniMonitorC2Label = 'MANDO TRAS.';
  static const String miniMonitorC3Label = 'MANDO FRONT.';
  static const String cameraPermissionPending = 'Permiso de cámara pendiente';
  static const String cameraSyntheticFallback = 'Cámara en modo sintético';
  static const String cameraSyntheticWireframeFallback =
      'Vista sintética 3D + Contornos IA';
  static const String lensFrontLiveBadge = 'Lente frontal · imagen física';
  static const String lensBackLiveBadge = 'Lente trasera · imagen física';
  static const String cameraInitializingBadge = 'Inicializando óptica…';
  static const String frustumCam1Label = 'DEMO · CÁMARA VISOR';
  static const String frustumCam2Label = 'DEMO · CÁMARA MANDO';

  static const Map<String, String> esTranslations = <String, String>{
    triCameraInspectorTitle: triCameraInspectorTitle,
    badgeCam2FloorTitle: badgeCam2FloorTitle,
    badgeCam3HandsTitle: badgeCam3HandsTitle,
    badgeCam1VisorTitle: badgeCam1VisorTitle,
    hideLiveCameraBtnLabel: hideLiveCameraBtnLabel,
    showLiveCameraBtnLabel: showLiveCameraBtnLabel,
    lensBackLabel: lensBackLabel,
    lensFrontLabel: lensFrontLabel,
    stereoHudSwitchTitle: stereoHudSwitchTitle,
    passthroughCurtainTitle: passthroughCurtainTitle,
    quickMix0Label: quickMix0Label,
    quickMix35Label: quickMix35Label,
    quickMix65Label: quickMix65Label,
    quickMix100Label: quickMix100Label,
    statureCalibrationTitle: statureCalibrationTitle,
    cameraPermissionPending: cameraPermissionPending,
    cameraSyntheticFallback: cameraSyntheticFallback,
    cameraInitializingBadge: cameraInitializingBadge,
  };

  static const Map<String, String> enTranslations = <String, String>{
    triCameraInspectorTitle: 'Cameras & sensing · two devices',
    badgeCam2FloorTitle: 'CONTROLLER · REAR LENS',
    badgeCam3HandsTitle: 'CONTROLLER · FRONT LENS',
    badgeCam1VisorTitle: 'VISOR · PHYSICAL CAMERA',
    hideLiveCameraBtnLabel: 'Hide visor camera',
    showLiveCameraBtnLabel: 'Visor camera view',
    lensBackLabel: 'Rear',
    lensFrontLabel: 'Front',
    stereoHudSwitchTitle: 'Show sensing HUD in both eyes',
    passthroughCurtainTitle: 'Camera passthrough mix',
    quickMix0Label: '0% VR World',
    quickMix35Label: '35% Camera',
    quickMix65Label: '65% Hybrid',
    quickMix100Label: '100% Camera View',
    statureCalibrationTitle: 'Height Calibration (H_user)',
    cameraPermissionPending: 'Camera permission pending',
    cameraSyntheticFallback: 'Camera in synthetic mode',
    cameraInitializingBadge: 'Initializing optics…',
  };

  static void registerTranslations() {
    VrTranslationRegistry.registerModule(
      moduleId: 'vrlizate_tracking',
      es: esTranslations,
      en: enTranslations,
    );
  }

  static String localized(String key) {
    registerTranslations();
    return key.tr;
  }
}

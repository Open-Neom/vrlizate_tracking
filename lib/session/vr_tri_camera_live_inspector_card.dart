import 'dart:async';
import 'dart:convert';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:vrlizate_scene/vrlizate_scene.dart';

import '../utils/constants/vr_constants.dart';
import '../utils/constants/vr_translation_constants.dart';
import 'vr_joystick_mini_frame_painter.dart';
import 'vr_passthrough_camera_feed.dart';
import 'vr_spatial_tracking_service.dart';
import 'vr_tri_camera_frustum_painter.dart';
import 'vr_visual_tracking_panel.dart';

/// Camera ownership, received summaries and an explicitly separate simulation.
/// A two-device connection is not proof of three simultaneous camera streams.
class VrTriCameraLiveInspectorCard extends StatefulWidget {
  const VrTriCameraLiveInspectorCard({super.key, required this.service});
  final VrSpatialTrackingService service;

  @override
  State<VrTriCameraLiveInspectorCard> createState() =>
      _VrTriCameraLiveInspectorCardState();
}

class _VrTriCameraLiveInspectorCardState
    extends State<VrTriCameraLiveInspectorCard> {
  CameraLensDirection _lensDirection = CameraLensDirection.back;
  Map<dynamic, dynamic>? _cameraDiagnostics;
  bool _readingCameraDiagnostics = false;

  Future<void> _readCameraDiagnostics() async {
    setState(() => _readingCameraDiagnostics = true);
    final result = await widget.service.readCameraCalibrationDiagnostics();
    if (!mounted) return;
    setState(() {
      _cameraDiagnostics = result;
      _readingCameraDiagnostics = false;
    });
    if (!const bool.fromEnvironment('dart.vm.product')) {
      debugPrint('[VrCameraCalibration] ${jsonEncode(result)}');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.service,
    builder: (context, _) => _buildInspector(context),
  );

  Widget _buildInspector(BuildContext context) {
    final service = widget.service;
    final body = service.latestBodyState;
    final simulated = service.simulationActive;
    final stature = body.anthropometry.statureMeters;
    final mixPct = (service.passthroughMix * 100).round();
    final previewEnabled = service.visorCameraPreviewEnabled;
    final segments = service.spaceMapper.allContourSegments;
    final rearFrame = service.joystickRearMiniFrame;
    final frontFrame = service.joystickFrontMiniFrame;

    return Container(
      key: const ValueKey(VrConstants.keyTriCameraLiveInspectorCard),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFF0B1325),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF00E5FF), width: 1.3),
      ),
      child: Material(
        color: Colors.transparent,
        child: DefaultTextStyle(
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 11.5,
            height: 1.4,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                VrTranslationConstants.triCameraInspectorTitle,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                simulated
                    ? 'SIMULACIÓN · los objetos y medidas siguientes son de demostración.'
                    : 'Datos recibidos y estado de cámaras · sin medición de cuerpo, ToF ni profundidad por Wi-Fi/Bluetooth.',
              ),
              const SizedBox(height: 8),
              Text(
                'VIO visor: ${service.tracking ? "seguimiento activo" : service.statusText}',
              ),
              Text(
                'Análisis C1: ${service.visorCamFrames} resúmenes · '
                'Mando trasera: ${service.joystickFloorFrames} · frontal: ${service.joystickUpperFrames}',
              ),
              VrVisualTrackingPanel(service: service),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: _monitor(
                      badge: VrTranslationConstants.badgeCam2FloorTitle,
                      hasFrame: rearFrame != null,
                      painter: VrJoystickMiniFramePainter(
                        lumaBytes: rearFrame,
                        isFloorCamera: true,
                        isLiveActive:
                            rearFrame != null &&
                            service.joystickActiveCameraRole ==
                                VrConstants.cameraRoleRearFloor,
                        showEstimates: simulated,
                        leftFootUv: simulated
                            ? service.joystickLeftFootUv
                            : null,
                        rightFootUv: simulated
                            ? service.joystickRightFootUv
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _monitor(
                      badge: VrTranslationConstants.badgeCam3HandsTitle,
                      hasFrame: frontFrame != null,
                      painter: VrJoystickMiniFramePainter(
                        lumaBytes: frontFrame,
                        isFloorCamera: false,
                        isLiveActive:
                            frontFrame != null &&
                            service.joystickActiveCameraRole ==
                                VrConstants.cameraRoleFrontUpper,
                        showEstimates: simulated,
                        handUv: simulated ? service.joystickHandUv : null,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'Miniaturas de luminancia 24 × 18; no son video completo. '
                'El mando usa una lente cada vez. La comparativa en tiempo real '
                'muestra la coincidencia angular/métrica estimada entre Visor y Joystick 2D.',
              ),
              const SizedBox(height: 10),
              _buildDualDeviceComparatorCard(service),
              const Divider(height: 24, color: Colors.white24),
              SwitchListTile.adaptive(
                key: const ValueKey(
                  VrConstants.keyToggleLiveCameraInspectorBtn,
                ),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Cámara y passthrough del visor',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: const Text(
                  'Apagar quita la imagen y su mezcla de la vista VR. '
                  'El seguimiento óptico explícito puede seguir analizando sin mostrarla. '
                  'Textura GPU a 15 FPS solicitados; análisis limitado por separado. '
                  'Pausa VIO mientras la cámara esté abierta; '
                  'en el visor se comparte la misma lente entre ambos ojos.',
                  style: TextStyle(color: Colors.white70, fontSize: 11),
                ),
                value: previewEnabled,
                onChanged: service.setVisorCameraPreviewEnabled,
              ),
              if (previewEnabled) ...[
                Align(
                  alignment: Alignment.centerRight,
                  child: OutlinedButton.icon(
                    key: const ValueKey(
                      VrConstants.keySwitchInspectorCameraLensBtn,
                    ),
                    onPressed: () => setState(() {
                      _lensDirection =
                          _lensDirection == CameraLensDirection.back
                          ? CameraLensDirection.front
                          : CameraLensDirection.back;
                    }),
                    icon: const Icon(
                      Icons.flip_camera_android_rounded,
                      size: 16,
                    ),
                    label: Text(
                      _lensDirection == CameraLensDirection.back
                          ? VrTranslationConstants.lensBackLabel
                          : VrTranslationConstants.lensFrontLabel,
                    ),
                  ),
                ),
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: SizedBox(
                    height: 190,
                    width: double.infinity,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        VrPassthroughCameraFeed(
                          lensDirection: _lensDirection,
                          service: service,
                          showLensBadge: true,
                          enableHardwareCamera: previewEnabled,
                        ),
                        if (simulated)
                          CustomPaint(
                            painter: VrSpatialWireframePainter(
                              segments: segments,
                              viewerPosition: service.latestHeadPosition,
                              viewerOrientation: service.latestHeadOrientation,
                              eyeOffsetMeters: 0,
                              opacity: 0.65,
                            ),
                          ),
                        if (simulated)
                          const Align(
                            alignment: Alignment.topCenter,
                            child: Text(
                              'Contornos de demostración',
                              style: TextStyle(color: Colors.amber),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              SwitchListTile.adaptive(
                key: const ValueKey(
                  VrConstants.keySpatialInspectorStereoHudSwitch,
                ),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  VrTranslationConstants.stereoHudSwitchTitle,
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: const Text(
                  VrTranslationConstants.stereoHudSwitchSubtitle,
                  style: TextStyle(color: Colors.white70, fontSize: 11),
                ),
                value: service.spatialInspectorHudEnabled,
                onChanged: service.setSpatialInspectorHudEnabled,
              ),
              SwitchListTile.adaptive(
                key: const ValueKey('spatial_bounding_boxes_switch'),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Mostrar cuadros delimitadores 3D (experimental)',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: const Text(
                  'Desactivado por defecto para no estorbar la vista; al activarse aplica suavizado temporal y coloreado por profundidad métrica.',
                  style: TextStyle(color: Colors.white70, fontSize: 11),
                ),
                value: service.showSpatialBoundingBoxes,
                onChanged: service.setShowSpatialBoundingBoxes,
              ),
              SwitchListTile.adaptive(
                key: const ValueKey('prefer_ultrawide_camera_switch'),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Preferir lente Ultra-Gran Angular / Eyefish (0.5×–0.6×)',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: const Text(
                  'Amplía el cono óptico (~120° FOV) para observar manos y entorno sin girar el cuello.',
                  style: TextStyle(color: Colors.white70, fontSize: 11),
                ),
                value: service.preferUltraWideCamera,
                onChanged: service.setPreferUltraWideCamera,
              ),
              const SizedBox(height: 6),
              Text(
                'Zoom óptico/espacial del visor · '
                '${VrOpticalZoomCurve.lensStageLabel(service.currentCameraZoomRatio, minZoom: service.minAvailableCameraZoom)} '
                '(rango ${service.minAvailableCameraZoom.toStringAsFixed(1)}× – ${service.maxAvailableCameraZoom.toStringAsFixed(0)}×)',
                style: const TextStyle(
                  color: Color(0xFF80DEEA),
                  fontWeight: FontWeight.w700,
                ),
              ),
              Slider(
                key: const ValueKey('visor_camera_zoom_slider'),
                value: service.normalizedCameraZoom01,
                min: 0.0,
                max: 1.0,
                divisions: 100,
                label:
                    '${service.currentCameraZoomRatio.toStringAsFixed(service.currentCameraZoomRatio < 10 ? 1 : 0)}×',
                onChanged: (v) =>
                    unawaited(service.setVisorCameraZoomNormalized(v)),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final preset in <double>[0.6, 1.0, 3.0, 10.0, 30.0, 100.0])
                    if (preset >= service.minAvailableCameraZoom - 0.15 &&
                        preset <= service.maxAvailableCameraZoom + 0.5)
                      ChoiceChip(
                        label: Text(
                          preset < 1.0
                              ? '${preset.toStringAsFixed(1)}× Eyefish'
                              : '${preset.toStringAsFixed(0)}×',
                        ),
                        selected:
                            (service.currentCameraZoomRatio - preset).abs() <=
                            (preset < 2.0 ? 0.15 : preset * 0.12),
                        onSelected: (_) =>
                            unawaited(service.setVisorCameraZoomRatio(preset)),
                      ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile.adaptive(
                key: const ValueKey('vmudra_tri_camera_switch'),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'vMudras Cyberneom Tri-Cámara (Visor + Joystick + PC)',
                  style: TextStyle(color: Colors.white, fontSize: 13),
                ),
                subtitle: Text(
                  'Estado: ${service.latestVMudraState.activeMudra.name} · '
                  'Confianza: ${(service.latestVMudraState.fusedConfidence * 100).round()}% · '
                  'Cámaras activas: ${service.latestVMudraState.contributingCameras.length}/3 · '
                  'Profundidad mano: ${service.latestVMudraState.dominantHandDepthMeters.toStringAsFixed(2)} m '
                  '(${VrDepthColorPalette.labelForDistanceMeters(service.latestVMudraState.dominantHandDepthMeters)})\n'
                  'Planificador baja latencia: ${service.activeSensingSchedule.reason} '
                  '(Visor CV: ${service.activeSensingSchedule.runVisorCvStream ? "${service.activeSensingSchedule.visorAnalysisIntervalMs} ms" : "0 Hz reposo"})',
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
                value: service.vMudraControlEnabled,
                onChanged: service.setVMudraControlEnabled,
              ),
              Text(
                '${VrTranslationConstants.passthroughCurtainTitle} · $mixPct%',
              ),
              Slider(
                key: const ValueKey(
                  VrConstants.keySettingsPassthroughMixSlider,
                ),
                value: service.passthroughMix,
                min: 0,
                max: 1,
                divisions: 20,
                label: '$mixPct%',
                onChanged: service.setPassthroughMix,
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _mixChip('Solo VR', 0, service),
                  _mixChip('35%', .35, service),
                  _mixChip('65%', .65, service),
                  _mixChip('Solo cámara', 1, service),
                ],
              ),
              const Text(
                'La cámara física debe estar habilitada para ver el entorno. '
                'Esta vista no detecta obstáculos ni sustituye mirar fuera del visor.',
              ),
              const Divider(height: 24, color: Colors.white24),
              Text(
                '${VrTranslationConstants.statureCalibrationTitle}: ${stature.toStringAsFixed(2)} m',
              ),
              Slider(
                key: const ValueKey(VrConstants.keySettingsUserStatureSlider),
                value: stature.clamp(
                  VrConstants.minStatureSliderMeters,
                  VrConstants.maxStatureSliderMeters,
                ),
                min: VrConstants.minStatureSliderMeters,
                max: VrConstants.maxStatureSliderMeters,
                divisions: 65,
                label: '${stature.toStringAsFixed(2)} m',
                onChanged: service.calibrateUserStature,
              ),
              const Text(
                'Estatura introducida por el usuario; la postura del avatar es una estimación, no una lectura biométrica.',
              ),
              const Divider(height: 24, color: Colors.white24),
              ExpansionTile(
                title: const Text('Diagnóstico avanzado de lentes'),
                subtitle: const Text(
                  'Datos ópticos publicados por el fabricante; no calculan la posición del otro teléfono.',
                ),
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('read-camera-calibration-diagnostics'),
                    onPressed: _readingCameraDiagnostics
                        ? null
                        : _readCameraDiagnostics,
                    icon: const Icon(Icons.camera_alt_outlined),
                    label: Text(
                      _readingCameraDiagnostics
                          ? 'Consultando…'
                          : 'Leer datos de lentes',
                    ),
                  ),
                  if (_cameraDiagnostics != null) ...[
                    const Text(
                      'Esta consulta solo aporta metadatos estáticos. El registro visual se calibra por separado.',
                    ),
                    SizedBox(
                      height: 180,
                      child: SingleChildScrollView(
                        child: SelectableText(
                          const JsonEncoder.withIndent(
                            '  ',
                          ).convert(_cameraDiagnostics),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              Container(
                key: const ValueKey(
                  VrConstants.keySpatialInputBindingVerificationPanel,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      VrTranslationConstants.verificationSectionTitle,
                      style: TextStyle(
                        color: Colors.amber,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Estos botones generan datos sintéticos para revisar el dibujo y las conexiones internas. '
                      'No verifican sensores físicos, escaneo RF, sonar o seguimiento corporal.',
                    ),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        OutlinedButton(
                          key: const ValueKey(
                            VrConstants.keyVerifyBipedalWalkBtn,
                          ),
                          onPressed: service.simulateBipedalWalkStep,
                          child: const Text(
                            VrTranslationConstants.verifyBipedalWalkLabel,
                          ),
                        ),
                        OutlinedButton(
                          key: const ValueKey(VrConstants.keyVerify360ScanBtn),
                          onPressed: service.simulate360MultiModalScanSweep,
                          child: const Text(
                            VrTranslationConstants.verify360ScanLabel,
                          ),
                        ),
                        OutlinedButton(
                          key: const ValueKey(VrConstants.keyVerifyHandTofBtn),
                          onPressed: service.simulateHandAndUltrasonicRanging,
                          child: const Text(
                            VrTranslationConstants.verifyHandTofLabel,
                          ),
                        ),
                        OutlinedButton(
                          key: const ValueKey(
                            VrConstants.keyVerifyAllChannelsBtn,
                          ),
                          onPressed: service.runFullSpatialBindingVerification,
                          child: const Text(
                            VrTranslationConstants.verifyAllChannelsLabel,
                          ),
                        ),
                        if (simulated)
                          TextButton.icon(
                            onPressed: service.clearSimulation,
                            icon: const Icon(Icons.close),
                            label: const Text('Cerrar simulación'),
                          ),
                      ],
                    ),
                    if (simulated) ...[
                      SizedBox(
                        height: 145,
                        width: double.infinity,
                        child: CustomPaint(
                          painter: VrTriCameraFrustumPainter(
                            bodyState: body,
                            passthroughMix: service.passthroughMix,
                          ),
                        ),
                      ),
                      Text(
                        'Esquema de demostración · ${segments.length} segmentos · '
                        '${service.scannedVoxelCount} puntos sintéticos',
                      ),
                    ],
                    Text(
                      service.lastVerificationReport,
                      key: const ValueKey(
                        VrConstants.keySpatialVerificationReportText,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _monitor({
    required String badge,
    required bool hasFrame,
    required CustomPainter painter,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        badge,
        style: const TextStyle(color: Color(0xFF7DD3FC), fontSize: 10),
      ),
      const SizedBox(height: 4),
      SizedBox(
        height: 82,
        width: double.infinity,
        child: hasFrame
            ? CustomPaint(painter: painter)
            : const Center(child: Text('Sin fotograma recibido')),
      ),
      Text(
        hasFrame ? 'Última miniatura recibida · 24 × 18' : 'Sin medición',
        style: const TextStyle(fontSize: 9.5),
      ),
    ],
  );

  Widget _buildDualDeviceComparatorCard(VrSpatialTrackingService service) {
    final profile = service.visorCameraFovProfile;
    final comp = service.latestHandComparison;
    final thermal = service.activeThermalPolicy;
    final boundary = service.latestBoundaryState;
    String fmtVec(dynamic v) {
      if (v == null) return '—';
      final x = (v.x * 100 as double).round();
      final y = (v.y * 100 as double).round();
      final z = (-v.z * 100 as double).round();
      return '(${x}cm, ${y}cm, ${z}cm)';
    }

    return Container(
      key: const ValueKey('vr_dual_device_hand_comparator_card'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF071020),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: profile.hasUltraWideFisheye
              ? const Color(0xFF34D399)
              : const Color(0xFF38BDF8),
          width: 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                profile.hasUltraWideFisheye
                    ? Icons.panorama_fisheye_rounded
                    : Icons.camera_alt_outlined,
                size: 15,
                color: profile.hasUltraWideFisheye
                    ? const Color(0xFF34D399)
                    : const Color(0xFF7DD3FC),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Comparativa de manos · ${profile.badgeLabel}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.2,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('vr_verify_fisheye_fov_btn'),
                onPressed: () =>
                    unawaited(service.refreshVisorCameraFovProfile()),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 26),
                ),
                child: const Text('Verificar FOV', style: TextStyle(fontSize: 10)),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            comp?.summaryBadge ??
                'Activa Passthrough o la cámara del Joystick 2D para comparar posiciones de manos en vivo.',
            style: const TextStyle(
              color: Color(0xFF7DD3FC),
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Visor · D=${fmtVec(comp?.visorRightMeters)} · '
            'I=${fmtVec(comp?.visorLeftMeters)}\n'
            'Mando · D=${fmtVec(comp?.joystickRightMeters)} · '
            'I=${fmtVec(comp?.joystickLeftMeters)}',
            style: const TextStyle(color: Colors.white70, fontSize: 10),
          ),
          if (comp != null && comp.pcSeesAnyHand)
            Text(
              'Faro · D=${fmtVec(comp.pcRightMeters)} · '
              'I=${fmtVec(comp.pcLeftMeters)}',
              style: const TextStyle(color: Colors.white70, fontSize: 10),
            ),
          if (comp != null)
            for (final match in comp.agreements)
              Text(
                '${match.hand == ControllerHand.left ? 'Izquierda' : 'Derecha'}'
                ' · ${match.pair.label} · ${match.percent}% '
                '(Δ ${(match.meters * 100).round()} cm)',
                style: const TextStyle(color: Colors.white70, fontSize: 10),
              ),
          if (comp?.agreementPercent != null) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: (comp!.agreementPercent! / 100.0).clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: Colors.white12,
              color: comp.agreementPercent! >= 70
                  ? const Color(0xFF34D399)
                  : const Color(0xFFFBBF24),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            'Térmico: ${thermal.statusLabel} · '
            'Guardián ARCore: ${boundary.planeCount} planos'
            '${boundary.floorY != null ? ' (piso ${boundary.floorY!.toStringAsFixed(2)} m)' : ''}',
            style: const TextStyle(color: Color(0xFFFDE68A), fontSize: 9.8),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              FilterChip(
                key: const ValueKey('vr_inspector_air_paint_chip'),
                label: Text(
                  service.airPaintEnabled ? 'Air Paint ON' : 'Air Paint MR',
                  style: const TextStyle(fontSize: 10),
                ),
                selected: service.airPaintEnabled,
                onSelected: service.setAirPaintEnabled,
              ),
              FilterChip(
                key: const ValueKey('vr_inspector_room_planes_chip'),
                label: const Text(
                  'Planos + Profundidad ARCore',
                  style: TextStyle(fontSize: 10),
                ),
                selected: service.arCoreRoomScanningEnabled,
                onSelected: service.setArCoreRoomScanningEnabled,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _mixChip(
    String label,
    double value,
    VrSpatialTrackingService service,
  ) => ChoiceChip(
    label: Text(label),
    selected: (service.passthroughMix - value).abs() < .05,
    onSelected: (_) => service.setPassthroughMix(value),
  );
}

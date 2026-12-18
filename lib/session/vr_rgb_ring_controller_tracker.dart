import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vrlizate_joystick/vrlizate_joystick.dart';

/// A single detected glowing RGB analog stick LED ring in a camera frame.
@immutable
class VrDetectedRgbRing {
  const VrDetectedRgbRing({
    required this.hand,
    required this.centerPxX,
    required this.centerPxY,
    required this.majorDiameterPx,
    required this.minorDiameterPx,
    required this.pixelCount,
    required this.hueDegrees,
    required this.hollowCenterScore,
    required this.confidence,
    required this.positionMeters,
  });

  final VrControllerHand hand;
  final double centerPxX;
  final double centerPxY;
  final double majorDiameterPx;
  final double minorDiameterPx;
  final int pixelCount;
  final double hueDegrees;

  /// `0..1` score measuring how much darker the central thumbstick cap is
  /// relative to the glowing RGB LED perimeter.
  final double hollowCenterScore;

  final double confidence;

  /// Camera-space 3D position in meters (`+X` right, `+Y` up, `-Z` forward).
  final vm.Vector3 positionMeters;

  double get depthMeters => -positionMeters.z;
}

/// Output of one optical RGB LED ring tracking frame from the visor rear camera.
@immutable
class VrRgbRingTrackingResult {
  const VrRgbRingTrackingResult({
    this.leftRing,
    this.rightRing,
    this.interControllerDistanceMeters,
    this.confidence = 0.0,
    required this.timestamp,
  });

  final VrDetectedRgbRing? leftRing;
  final VrDetectedRgbRing? rightRing;

  /// True 3D Euclidean distance in meters between both KS31 controllers when
  /// both illuminated RGB rings are visible in the camera frame.
  final double? interControllerDistanceMeters;

  /// Overall tracking confidence (`0..1`).
  final double confidence;

  final DateTime timestamp;

  bool get hasBothControllers =>
      leftRing != null &&
      rightRing != null &&
      interControllerDistanceMeters != null;

  /// Feeds this optical observation directly into a [VrMiniControllerMapper]'s
  /// Dual-IMU fusion estimator when both controllers are locked.
  bool applyToMapper(VrMiniControllerMapper mapper) {
    final dist = interControllerDistanceMeters;
    if (!hasBothControllers || dist == null) return false;
    mapper.applyOpticalControllerDistance(
      distanceMeters: dist,
      confidence: confidence,
      leftPositionMeters: leftRing!.positionMeters,
      rightPositionMeters: rightRing!.positionMeters,
      timestamp: timestamp,
    );
    return true;
  }
}

class _RingBlob {
  int minX = 0x7fffffff;
  int maxX = 0;
  int minY = 0x7fffffff;
  int maxY = 0;
  double sumX = 0.0;
  double sumY = 0.0;
  double sumR = 0.0;
  double sumG = 0.0;
  double sumB = 0.0;
  double sumV = 0.0;
  int count = 0;
}

/// Real-time optical tracker for the illuminated **LinYuvo KS31** thumbstick
/// RGB LED rings using the exposed rear smartphone camera in the VR visor.
///
/// Exploits two physical invariants of the KS31 hardware:
/// 1. Each half has a high-saturation glowing LED ring (`24.5 mm` outer
///    diameter) encircling a dark matte thumbstick cap (distinctive annular
///    signature that rejects white ceiling lights and flat wall reflections).
/// 2. Under perspective projection, the major axis of a tilted 3D circle's
///    projected ellipse remains equal to its un-foreshortened apparent diameter
///    $D_{\text{px}} = f_x \cdot D_{\text{real}} / Z$, enabling accurate 3D
///    position and real physical `interControllerDistanceMeters` even while the
///    user tilts the controllers naturally.
class VrRgbRingControllerTracker {
  VrRgbRingControllerTracker({
    this.ringOuterDiameterMeters =
        VrKs31StandardSpec.rgbStickRingOuterDiameterMeters,
    this.horizontalFovDegrees = 68.0,
    this.minBrightness = 0.58,
    this.minSaturation = 0.42,
    this.minRingDiameterPx = 6.0,
    this.maxRingDiameterPx = 140.0,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Known physical outer diameter of the KS31 analog stick LED ring (`24.5 mm`).
  final double ringOuterDiameterMeters;

  /// Horizontal camera field of view in degrees (typically 65°–78° on smartphones).
  final double horizontalFovDegrees;

  /// Minimum HSV Value (`0..1`) for a pixel to count as an active LED emitter.
  final double minBrightness;

  /// Minimum HSV Saturation (`0..1`) to reject neutral/white ambient lamps.
  final double minSaturation;

  final double minRingDiameterPx;
  final double maxRingDiameterPx;
  final DateTime Function() _clock;

  double? _prevLeftX;
  double? _prevRightX;

  /// Processes one `RGBA8888` image buffer (`4 * width * height` bytes) and
  /// returns the detected Left/Right RGB rings plus physical 3D separation.
  VrRgbRingTrackingResult processRgbaFrame({
    required Uint8List rgbaBytes,
    required int width,
    required int height,
    int stride = 1,
    DateTime? timestamp,
  }) {
    final ts = timestamp ?? _clock();
    if (width <= 4 || height <= 4 || rgbaBytes.length < width * height * 4) {
      return VrRgbRingTrackingResult(timestamp: ts);
    }

    final step = stride < 1 ? 1 : stride;
    final gw = (width + step - 1) ~/ step;
    final gh = (height + step - 1) ~/ step;
    final mask = Uint8List(gw * gh);
    final luma = Uint8List(gw * gh);

    // 1. Segment bright saturated chromatic LED pixels in one linear pass.
    for (var gy = 0; gy < gh; gy++) {
      final py = (gy * step).clamp(0, height - 1);
      final rowOffset = py * width * 4;
      final gridRow = gy * gw;
      for (var gx = 0; gx < gw; gx++) {
        final px = (gx * step).clamp(0, width - 1);
        final idx = rowOffset + px * 4;
        final r = rgbaBytes[idx];
        final g = rgbaBytes[idx + 1];
        final b = rgbaBytes[idx + 2];

        final maxC = math.max(r, math.max(g, b));
        final minC = math.min(r, math.min(g, b));
        luma[gridRow + gx] = maxC;

        if (maxC == 0) continue;
        final v = maxC / 255.0;
        final s = (maxC - minC) / maxC;
        if (v >= minBrightness && s >= minSaturation) {
          mask[gridRow + gx] = 1;
        }
      }
    }

    // 2. Extract 8-connected components via iterative flood-fill (zero recursion).
    final visited = Uint8List(gw * gh);
    final queue = Int32List(gw * gh);
    final blobs = <_RingBlob>[];

    for (var sy = 0; sy < gh; sy++) {
      for (var sx = 0; sx < gw; sx++) {
        final start = sy * gw + sx;
        if (mask[start] == 0 || visited[start] != 0) continue;

        final blob = _RingBlob();
        var head = 0;
        var tail = 0;
        queue[tail++] = start;
        visited[start] = 1;

        while (head < tail) {
          final cur = queue[head++];
          final cy = cur ~/ gw;
          final cx = cur - cy * gw;

          final px = (cx * step).clamp(0, width - 1);
          final py = (cy * step).clamp(0, height - 1);
          final rgbIdx = (py * width + px) * 4;
          final r = rgbaBytes[rgbIdx].toDouble();
          final g = rgbaBytes[rgbIdx + 1].toDouble();
          final b = rgbaBytes[rgbIdx + 2].toDouble();

          if (px < blob.minX) blob.minX = px;
          if (px > blob.maxX) blob.maxX = px;
          if (py < blob.minY) blob.minY = py;
          if (py > blob.maxY) blob.maxY = py;
          blob.sumX += px;
          blob.sumY += py;
          blob.sumR += r;
          blob.sumG += g;
          blob.sumB += b;
          blob.sumV += math.max(r, math.max(g, b)) / 255.0;
          blob.count++;

          for (var dy = -1; dy <= 1; dy++) {
            final ny = cy + dy;
            if (ny < 0 || ny >= gh) continue;
            final nRow = ny * gw;
            for (var dx = -1; dx <= 1; dx++) {
              if (dx == 0 && dy == 0) continue;
              final nx = cx + dx;
              if (nx < 0 || nx >= gw) continue;
              final nIdx = nRow + nx;
              if (mask[nIdx] != 0 && visited[nIdx] == 0) {
                visited[nIdx] = 1;
                queue[tail++] = nIdx;
              }
            }
          }
        }

        if (blob.count >= 6) {
          blobs.add(blob);
        }
      }
    }

    if (blobs.isEmpty) {
      return VrRgbRingTrackingResult(timestamp: ts);
    }

    // 3. Score blobs for KS31 annular ring geometry and lift to 3D via pinhole FOV.
    final fovRad = horizontalFovDegrees * math.pi / 180.0;
    final fx = (width * 0.5) / math.tan(fovRad * 0.5);
    final candidates = <_ScoredCandidate>[];

    for (final blob in blobs) {
      final bw = (blob.maxX - blob.minX + step).toDouble();
      final bh = (blob.maxY - blob.minY + step).toDouble();
      final majorPx = math.max(bw, bh);
      final minorPx = math.min(bw, bh);
      if (majorPx < minRingDiameterPx || majorPx > maxRingDiameterPx) continue;

      final aspect = minorPx / majorPx;
      if (aspect < 0.35) continue; // Reject thin strips/bars (allow up to ~70° tilt).

      final cx = blob.sumX / blob.count;
      final cy = blob.sumY / blob.count;
      final gxCenter = (cx / step).round().clamp(0, gw - 1);
      final gyCenter = (cy / step).round().clamp(0, gh - 1);

      // Measure dark thumbstick cap at centroid vs bright glowing LED perimeter.
      final centerMask = mask[gyCenter * gw + gxCenter];
      final centerV = luma[gyCenter * gw + gxCenter] / 255.0;
      final rimV = (blob.sumV / blob.count).clamp(0.01, 1.0);
      final contrast = ((rimV - centerV) / rimV).clamp(0.0, 1.0);
      final hollowScore = centerMask == 0
          ? (0.55 + 0.45 * contrast).clamp(0.0, 1.0)
          : (0.25 * contrast).clamp(0.0, 0.35);

      // Compute expected fill ratio: an annular ring occupies ~15%–72% of its
      // bounding box area (less than a solid glowing blob).
      final bboxCells = math.max(1.0, (bw / step) * (bh / step));
      final fillRatio = (blob.count / bboxCells).clamp(0.0, 1.0);
      final fillScore = (fillRatio >= 0.12 && fillRatio <= 0.78) ? 1.0 : 0.45;

      // Pinhole depth from circle major-axis projective invariant.
      final depthMeters = (fx * ringOuterDiameterMeters) / majorPx;
      if (depthMeters < 0.12 || depthMeters > 1.80) continue;

      final posX = ((cx - width * 0.5) * depthMeters) / fx;
      final posY = -((cy - height * 0.5) * depthMeters) / fx;
      final pos3D = vm.Vector3(posX, posY, -depthMeters);

      final confidence =
          (0.35 * hollowScore +
                  0.25 * fillScore +
                  0.25 * aspect.clamp(0.0, 1.0) +
                  0.15 * (blob.count / 36.0).clamp(0.2, 1.0))
              .clamp(0.0, 1.0);

      final hue = _rgbToHueDegrees(
        blob.sumR / blob.count,
        blob.sumG / blob.count,
        blob.sumB / blob.count,
      );

      candidates.add(
        _ScoredCandidate(
          cx: cx,
          cy: cy,
          majorPx: majorPx,
          minorPx: minorPx,
          count: blob.count,
          hue: hue,
          hollowScore: hollowScore,
          confidence: confidence,
          positionMeters: pos3D,
        ),
      );
    }

    if (candidates.isEmpty) {
      return VrRgbRingTrackingResult(timestamp: ts);
    }

    candidates.sort((a, b) => b.confidence.compareTo(a.confidence));

    // Pick top 2 spatially distinct ring candidates.
    final first = candidates.first;
    _ScoredCandidate? second;
    for (var i = 1; i < candidates.length; i++) {
      final c = candidates[i];
      final dx = c.cx - first.cx;
      final dy = c.cy - first.cy;
      final pixelDist = math.sqrt(dx * dx + dy * dy);
      if (pixelDist >= math.max(first.majorPx, c.majorPx) * 0.9) {
        second = c;
        break;
      }
    }

    if (second == null) {
      final hand = _assignSingleHand(first.cx, width);
      final ring = first.toRing(hand);
      return VrRgbRingTrackingResult(
        leftRing: hand == VrControllerHand.left ? ring : null,
        rightRing: hand == VrControllerHand.right ? ring : null,
        confidence: ring.confidence * 0.5,
        timestamp: ts,
      );
    }

    // Order Left vs Right (smaller image X = Left controller in camera view).
    final leftCand = first.cx <= second.cx ? first : second;
    final rightCand = first.cx <= second.cx ? second : first;
    _prevLeftX = leftCand.cx;
    _prevRightX = rightCand.cx;

    final leftRing = leftCand.toRing(VrControllerHand.left);
    final rightRing = rightCand.toRing(VrControllerHand.right);
    final distance3D = leftRing.positionMeters.distanceTo(
      rightRing.positionMeters,
    );
    final pairConfidence = math.min(leftRing.confidence, rightRing.confidence);

    return VrRgbRingTrackingResult(
      leftRing: leftRing,
      rightRing: rightRing,
      interControllerDistanceMeters: distance3D,
      confidence: pairConfidence,
      timestamp: ts,
    );
  }

  /// Processes an Android `NV21` (`YUV420SP`) camera frame directly by
  /// converting sampled pixels on the fly into RGB ring segmentation.
  VrRgbRingTrackingResult processNv21Frame({
    required Uint8List nv21Bytes,
    required int width,
    required int height,
    int stride = 2,
    DateTime? timestamp,
  }) {
    final ts = timestamp ?? _clock();
    final yPlaneLen = width * height;
    if (width <= 4 ||
        height <= 4 ||
        nv21Bytes.length < yPlaneLen + (yPlaneLen ~/ 2)) {
      return VrRgbRingTrackingResult(timestamp: ts);
    }
    final step = stride < 1 ? 1 : stride;
    final sw = (width + step - 1) ~/ step;
    final sh = (height + step - 1) ~/ step;
    final rgba = Uint8List(sw * sh * 4);

    for (var sy = 0; sy < sh; sy++) {
      final py = (sy * step).clamp(0, height - 1);
      final uvRow = yPlaneLen + (py >> 1) * width;
      final outRow = sy * sw * 4;
      for (var sx = 0; sx < sw; sx++) {
        final px = (sx * step).clamp(0, width - 1);
        final yVal = nv21Bytes[py * width + px];
        final uvIdx = uvRow + (px & ~1);
        final vVal = nv21Bytes[uvIdx] - 128;
        final uVal = nv21Bytes[uvIdx + 1] - 128;

        final r = (yVal + (1.402 * vVal)).round().clamp(0, 255);
        final g = (yVal - (0.344136 * uVal) - (0.714136 * vVal))
            .round()
            .clamp(0, 255);
        final b = (yVal + (1.772 * uVal)).round().clamp(0, 255);

        final outIdx = outRow + sx * 4;
        rgba[outIdx] = r;
        rgba[outIdx + 1] = g;
        rgba[outIdx + 2] = b;
        rgba[outIdx + 3] = 255;
      }
    }

    // Process the downsampled RGBA frame (scaling focal length naturally via sw).
    final scaled = processRgbaFrame(
      rgbaBytes: rgba,
      width: sw,
      height: sh,
      stride: 1,
      timestamp: ts,
    );
    return scaled;
  }

  void reset() {
    _prevLeftX = null;
    _prevRightX = null;
  }

  VrControllerHand _assignSingleHand(double cx, int width) {
    final pl = _prevLeftX;
    final pr = _prevRightX;
    if (pl != null && pr != null) {
      return (cx - pl).abs() <= (cx - pr).abs()
          ? VrControllerHand.left
          : VrControllerHand.right;
    }
    return cx < width * 0.5 ? VrControllerHand.left : VrControllerHand.right;
  }

  static double _rgbToHueDegrees(double r, double g, double b) {
    final rn = r / 255.0;
    final gn = g / 255.0;
    final bn = b / 255.0;
    final maxC = math.max(rn, math.max(gn, bn));
    final minC = math.min(rn, math.min(gn, bn));
    final delta = maxC - minC;
    if (delta < 1e-4) return 0.0;
    double hue;
    if (maxC == rn) {
      hue = ((gn - bn) / delta) % 6.0;
    } else if (maxC == gn) {
      hue = ((bn - rn) / delta) + 2.0;
    } else {
      hue = ((rn - gn) / delta) + 4.0;
    }
    hue *= 60.0;
    if (hue < 0) hue += 360.0;
    return hue;
  }
}

class _ScoredCandidate {
  const _ScoredCandidate({
    required this.cx,
    required this.cy,
    required this.majorPx,
    required this.minorPx,
    required this.count,
    required this.hue,
    required this.hollowScore,
    required this.confidence,
    required this.positionMeters,
  });

  final double cx;
  final double cy;
  final double majorPx;
  final double minorPx;
  final int count;
  final double hue;
  final double hollowScore;
  final double confidence;
  final vm.Vector3 positionMeters;

  VrDetectedRgbRing toRing(VrControllerHand hand) => VrDetectedRgbRing(
    hand: hand,
    centerPxX: cx,
    centerPxY: cy,
    majorDiameterPx: majorPx,
    minorDiameterPx: minorPx,
    pixelCount: count,
    hueDegrees: hue,
    hollowCenterScore: hollowScore,
    confidence: confidence,
    positionMeters: positionMeters,
  );
}

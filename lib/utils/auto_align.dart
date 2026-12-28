import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'perspective.dart';

/// 2枚の写真を「画像の明暗パターン」で直接照合した結果。
class RegistrationResult {
  /// overlay の正規化座標 (0..1) → base の正規化座標 (0..1) への射影変換。
  /// 9要素（3x3 行列の行優先）で、h[8] は 1 に正規化してある。
  final List<double> homography;

  /// 収束後の1画素あたり二乗残差（0 に近いほどよく重なっている）
  final double residual;

  /// ECC による精密化が実際に効いたか
  final bool refined;

  /// 検出した基準画像の用紙の四隅（画像を 0..1 で正規化）
  final List<Offset> baseQuad;

  /// 検出した重ね画像の用紙の四隅（画像を 0..1 で正規化）
  final List<Offset> overlayQuad;

  const RegistrationResult({
    required this.homography,
    required this.residual,
    required this.refined,
    required this.baseQuad,
    required this.overlayQuad,
  });
}

/// 2枚の写真がどれくらい一致しているかの指標。
class MatchScore {
  /// 正規化相互相関（-1〜1、1 が完全一致）
  final double correlation;

  /// 重なっている面積の割合（0〜1）。小さいときは数値の信頼性が低い
  final double overlap;

  const MatchScore({required this.correlation, required this.overlap});

  /// 一致率（0〜100）。負の相関は 0% として扱う
  double get percent => correlation.isNaN
      ? 0
      : (correlation.clamp(0.0, 1.0) * 100.0);

  /// 面積が十分に重なっていて、数値を信用してよいか
  bool get reliable => overlap >= 0.15;
}

/// 検出に失敗したときの初期値（画像全体の四隅）
const List<Offset> kFullQuad = [
  Offset(0, 0),
  Offset(1, 0),
  Offset(1, 1),
  Offset(0, 1),
];

/// 3x3 射影変換を点に適用する。
Offset applyHomography(List<double> h, Offset p) {
  final w = h[6] * p.dx + h[7] * p.dy + h[8];
  if (w.abs() < 1e-12) return p;
  return Offset(
    (h[0] * p.dx + h[1] * p.dy + h[2]) / w,
    (h[3] * p.dx + h[4] * p.dy + h[5]) / w,
  );
}

/// 射影変換の逆行列（9要素）。
List<double> invertHomography(List<double> h) {
  final a = h[0], b = h[1], c = h[2];
  final d = h[3], e = h[4], f = h[5];
  final g = h[6], k = h[7], l = h[8];
  final det = a * (e * l - f * k) - b * (d * l - f * g) + c * (d * k - e * g);
  if (det.abs() < 1e-14) return List<double>.from(h);
  final inv = <double>[
    (e * l - f * k) / det,
    (c * k - b * l) / det,
    (b * f - c * e) / det,
    (f * g - d * l) / det,
    (a * l - c * g) / det,
    (c * d - a * f) / det,
    (d * k - e * g) / det,
    (b * g - a * k) / det,
    (a * e - b * d) / det,
  ];
  return _normalizeHomography(inv);
}

List<double> _normalizeHomography(List<double> h) {
  final s = h[8];
  if (s.abs() < 1e-14) return List<double>.from(h);
  return [for (final v in h) v / s];
}

List<double> _quadHomography(List<Offset> from, List<Offset> to) {
  final m = homographyFromQuad(from, to);
  // Matrix4 の列優先で入っているので 3x3 の行優先に戻す
  return _normalizeHomography([
    m[0], m[4], m[12],
    m[1], m[5], m[13],
    m[3], m[7], m[15],
  ]);
}

/// 2枚の写真を自動照合する。
///
/// 1. 白い紙（名刺など）の四隅を検出して大まかな位置合わせをする
/// 2. 画像の明暗パターンを直接照合（ECC 法）して、回転・拡大・遠近のずれを詰める
///
/// うまく合わなかった場合は null を返す。
Future<RegistrationResult?> registerOverlayImages(
  ui.Image base,
  ui.Image overlay,
) async {
  List<Offset> baseQuad;
  List<Offset> overlayQuad;
  try {
    baseQuad = await detectCardCorners(base) ?? kFullQuad;
    overlayQuad = await detectCardCorners(overlay) ?? kFullQuad;
  } catch (_) {
    baseQuad = kFullQuad;
    overlayQuad = kFullQuad;
  }

  var hInv = invertHomography(_quadHomography(overlayQuad, baseQuad));

  var refined = false;
  var residual = double.infinity;

  // 粗い解像度。ここで 4 通りの向き（0/90/180/270度）を試して最も合うものを選ぶ
  final coarseB = await _grayFrom(base, 96);
  final coarseO = await _grayFrom(overlay, 96);

  if (coarseB != null && coarseO != null) {
    List<double>? bestH;
    var bestErr = double.infinity;
    for (var shift = 0; shift < 4; shift++) {
      final rotated = [
        for (var i = 0; i < 4; i++) overlayQuad[(i + shift) % 4],
      ];
      var cand = invertHomography(_quadHomography(rotated, baseQuad));
      final res = _eccRefine(coarseB, coarseO, cand, 24, 1);
      if (res == null) continue;
      cand = res.$1;
      // 縦書きの名刺などは、90度回した解も残差が近くなりがち。
      // 写真はふつう同じ向きに撮るので、回転させた候補には不利な係数をかける。
      final score = res.$2 * (shift == 0 ? 1.0 : 1.6);
      if (score < bestErr) {
        bestErr = score;
        bestH = cand;
      }
    }
    if (bestH != null) {
      hInv = bestH;
      residual = bestErr;
      refined = true;
    }
  }

  // 粗い解像度から順に詰めていく
  const scales = [128, 256, 480];
  const iters = [24, 20, 14];
  const strides = [1, 1, 2];

  for (var s = 0; s < scales.length; s++) {
    final b = await _grayFrom(base, scales[s]);
    final o = await _grayFrom(overlay, scales[s]);
    if (b == null || o == null) continue;

    final res = _eccRefine(b, o, hInv, iters[s], strides[s]);
    if (res != null) {
      hInv = res.$1;
      residual = res.$2;
      refined = true;
    }
  }

  final h = invertHomography(hInv);

  // 妥当性チェック：四隅が極端に狂っていたら失敗とみなす
  final mapped = overlayQuad.map((p) => applyHomography(h, p)).toList();
  for (final p in mapped) {
    if (!p.dx.isFinite || !p.dy.isFinite) return null;
    if (p.dx.abs() > 4 || p.dy.abs() > 4) return null;
  }

  return RegistrationResult(
    homography: h,
    residual: residual.isFinite ? residual : 0,
    refined: refined,
    baseQuad: baseQuad,
    overlayQuad: overlayQuad,
  );
}

/// 2枚の写真の一致率（正規化相互相関）を計算する。
///
/// [h] は overlay の正規化座標 (0..1) → base の正規化座標 (0..1) の射影変換。
/// 縮尺・傾き・遠近を合わせた状態での「模様の似具合」を 0〜1 で返す。
Future<MatchScore> computeMatchScore(
  ui.Image base,
  ui.Image overlay,
  List<double> h,
) async {
  const maxDim = 256;
  final b = await _grayFrom(base, maxDim);
  final o = await _grayFrom(overlay, maxDim);
  if (b == null || o == null) {
    return const MatchScore(correlation: 0, overlap: 0);
  }
  final hInv = invertHomography(h);

  var sumB = 0.0, sumO = 0.0, sumBB = 0.0, sumOO = 0.0, sumBO = 0.0;
  var count = 0;
  var total = 0;

  for (var j = 0; j < b.h; j++) {
    final v = (j + 0.5) / b.h;
    for (var i = 0; i < b.w; i++) {
      total++;
      final u = (i + 0.5) / b.w;
      // base の点 → overlay の点へ（base→overlay の変換は h の逆行列）
      final ww = hInv[6] * u + hInv[7] * v + 1.0;
      if (ww.abs() < 1e-9) continue;
      final x = (hInv[0] * u + hInv[1] * v + hInv[2]) / ww;
      final y = (hInv[3] * u + hInv[4] * v + hInv[5]) / ww;
      if (x < 0 || x > 1 || y < 0 || y > 1) continue;

      final ox = x * o.w - 0.5;
      final oy = y * o.h - 0.5;
      final x0 = ox.floor();
      final y0 = oy.floor();
      if (x0 < 0 || y0 < 0 || x0 + 1 >= o.w || y0 + 1 >= o.h) continue;
      final fx = ox - x0;
      final fy = oy - y0;
      final i00 = y0 * o.w + x0;
      final i10 = i00 + 1;
      final i01 = i00 + o.w;
      final i11 = i01 + 1;
      final ov = o.data[i00] * (1 - fx) * (1 - fy) +
          o.data[i10] * fx * (1 - fy) +
          o.data[i01] * (1 - fx) * fy +
          o.data[i11] * fx * fy;
      final bv = b.data[j * b.w + i];
      sumB += bv;
      sumO += ov;
      sumBB += bv * bv;
      sumOO += ov * ov;
      sumBO += bv * ov;
      count++;
    }
  }

  if (count < 64) return const MatchScore(correlation: 0, overlap: 0);

  final n = count.toDouble();
  final meanB = sumB / n;
  final meanO = sumO / n;
  final varB = sumBB / n - meanB * meanB;
  final varO = sumOO / n - meanO * meanO;
  final cov = sumBO / n - meanB * meanO;
  final denom = math.sqrt(math.max(varB, 0) * math.max(varO, 0));
  final corr = denom > 1e-9 ? cov / denom : 0.0;

  return MatchScore(
    correlation: corr,
    overlap: count / math.max(total, 1),
  );
}

// ---------------------------------------------------------------- 内部実装

class _Gray {
  final int w;
  final int h;
  final Float32List data;
  final Float32List gx;
  final Float32List gy;
  _Gray(this.w, this.h, this.data, this.gx, this.gy);
}

Future<_Gray?> _grayFrom(ui.Image src, int maxDim) async {
  final scale = maxDim / math.max(src.width, src.height);
  final w = math.max(16, (src.width * scale).round());
  final h = math.max(16, (src.height * scale).round());

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    src,
    Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final small = await picture.toImage(w, h);
  final bytes = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (bytes == null) return null;
  final raw = bytes.buffer.asUint8List();

  final n = w * h;
  final lum = Float32List(n);
  double sum = 0;
  double sum2 = 0;
  for (var i = 0; i < n; i++) {
    final p = i * 4;
    final v = 0.299 * raw[p] + 0.587 * raw[p + 1] + 0.114 * raw[p + 2];
    lum[i] = v;
    sum += v;
    sum2 += v * v;
  }
  final mean = sum / n;
  final variance = (sum2 / n) - mean * mean;
  final std = math.sqrt(math.max(variance, 1e-3));
  for (var i = 0; i < n; i++) {
    lum[i] = (lum[i] - mean) / std;
  }

  // 正規化座標あたりの勾配（x 方向は w 倍、y 方向は h 倍）
  final gx = Float32List(n);
  final gy = Float32List(n);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final xm = x > 0 ? x - 1 : x;
      final xp = x < w - 1 ? x + 1 : x;
      final ym = y > 0 ? y - 1 : y;
      final yp = y < h - 1 ? y + 1 : y;
      final i = y * w + x;
      gx[i] = (lum[y * w + xp] - lum[y * w + xm]) * 0.5 * w;
      gy[i] = (lum[yp * w + x] - lum[ym * w + x]) * 0.5 * h;
    }
  }

  return _Gray(w, h, lum, gx, gy);
}

double _meanSquaredError(
  _Gray b,
  _Gray o,
  List<double> h,
  int stride,
) {
  var sum = 0.0;
  var count = 0;
  for (var j = 0; j < b.h; j += stride) {
    final v = (j + 0.5) / b.h;
    for (var i = 0; i < b.w; i += stride) {
      final u = (i + 0.5) / b.w;
      final ww = h[6] * u + h[7] * v + 1.0;
      if (ww.abs() < 1e-9) continue;
      final x = (h[0] * u + h[1] * v + h[2]) / ww;
      final y = (h[3] * u + h[4] * v + h[5]) / ww;
      if (x < 0 || x > 1 || y < 0 || y > 1) continue;
      final ox = x * o.w - 0.5;
      final oy = y * o.h - 0.5;
      final x0 = ox.floor();
      final y0 = oy.floor();
      if (x0 < 0 || y0 < 0 || x0 + 1 >= o.w || y0 + 1 >= o.h) continue;
      final fx = ox - x0;
      final fy = oy - y0;
      final i00 = y0 * o.w + x0;
      final i10 = i00 + 1;
      final i01 = i00 + o.w;
      final i11 = i01 + 1;
      final ov = o.data[i00] * (1 - fx) * (1 - fy) +
          o.data[i10] * fx * (1 - fy) +
          o.data[i01] * (1 - fx) * fy +
          o.data[i11] * fx * fy;
      final r = ov - b.data[j * b.w + i];
      sum += r * r;
      count++;
    }
  }
  if (count == 0) return double.infinity;
  return sum / count;
}

/// ガウス・ニュートン法で射影変換 h（base 正規化→overlay 正規化）を詰める。
(List<double>, double)? _eccRefine(
  _Gray b,
  _Gray o,
  List<double> hInit,
  int maxIter,
  int stride,
) {
  var h = List<double>.from(hInit);
  var err = _meanSquaredError(b, o, h, stride);
  if (!err.isFinite) return null;

  for (var iter = 0; iter < maxIter; iter++) {
    final a = List<List<double>>.generate(8, (_) => List<double>.filled(8, 0));
    final gv = List<double>.filled(8, 0);
    var count = 0;

    for (var j = 0; j < b.h; j += stride) {
      final v = (j + 0.5) / b.h;
      for (var i = 0; i < b.w; i += stride) {
        final u = (i + 0.5) / b.w;
        final ww = h[6] * u + h[7] * v + 1.0;
        if (ww.abs() < 1e-9) continue;
        final x = (h[0] * u + h[1] * v + h[2]) / ww;
        final y = (h[3] * u + h[4] * v + h[5]) / ww;
        if (x < 0 || x > 1 || y < 0 || y > 1) continue;
        final ox = x * o.w - 0.5;
        final oy = y * o.h - 0.5;
        final x0 = ox.floor();
        final y0 = oy.floor();
        if (x0 < 0 || y0 < 0 || x0 + 1 >= o.w || y0 + 1 >= o.h) continue;
        final fx = ox - x0;
        final fy = oy - y0;
        final i00 = y0 * o.w + x0;
        final i10 = i00 + 1;
        final i01 = i00 + o.w;
        final i11 = i01 + 1;
        final w00 = (1 - fx) * (1 - fy);
        final w10 = fx * (1 - fy);
        final w01 = (1 - fx) * fy;
        final w11 = fx * fy;

        final ov = o.data[i00] * w00 +
            o.data[i10] * w10 +
            o.data[i01] * w01 +
            o.data[i11] * w11;
        final sx = o.gx[i00] * w00 + o.gx[i10] * w10 + o.gx[i01] * w01 + o.gx[i11] * w11;
        final sy = o.gy[i00] * w00 + o.gy[i10] * w10 + o.gy[i01] * w01 + o.gy[i11] * w11;

        final r = ov - b.data[j * b.w + i];

        final inv = 1.0 / ww;
        final s = sx * x + sy * y;
        final jv = <double>[
          sx * u * inv,
          sx * v * inv,
          sx * inv,
          sy * u * inv,
          sy * v * inv,
          sy * inv,
          -u * s * inv,
          -v * s * inv,
        ];

        for (var p = 0; p < 8; p++) {
          final jp = jv[p];
          gv[p] += jp * r;
          for (var q = p; q < 8; q++) {
            a[p][q] += jp * jv[q];
          }
        }
        count++;
      }
    }
    if (count < 64) break;

    // 対称行列に戻す
    for (var p = 0; p < 8; p++) {
      for (var q = p; q < 8; q++) {
        a[q][p] = a[p][q];
      }
    }

    // 減衰付き（レーベンバーグ）で解く
    var trace = 0.0;
    for (var p = 0; p < 8; p++) {
      trace += a[p][p];
    }
    final damp = math.max(trace * 1e-6, 1e-9);
    final m = List<List<double>>.generate(8, (_) => List<double>.filled(9, 0));
    for (var p = 0; p < 8; p++) {
      for (var q = 0; q < 8; q++) {
        m[p][q] = a[p][q];
      }
      m[p][p] += damp;
      m[p][8] = -gv[p];
    }
    final delta = solveLinearSystem(m, 8);

    // 線探索：誤差が減るまでステップを縮める
    var step = 1.0;
    var accepted = false;
    for (var k = 0; k < 6; k++) {
      final cand = [
        for (var p = 0; p < 8; p++) h[p] + delta[p] * step,
        h[8],
      ];
      final e = _meanSquaredError(b, o, cand, stride);
      if (e < err) {
        h = _normalizeHomography(cand);
        err = e;
        accepted = true;
        break;
      }
      step *= 0.5;
    }
    if (!accepted) break;

    var maxDelta = 0.0;
    for (var p = 0; p < 8; p++) {
      maxDelta = math.max(maxDelta, (delta[p] * step).abs());
    }
    if (maxDelta < 1e-7) break;
  }

  if (!err.isFinite) return null;
  return (h, err);
}

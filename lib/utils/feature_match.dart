import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'perspective.dart';

/// 文字や絵の「特徴点」どうしを結びつけて求めた位置合わせ。
class FeatureMatch {
  /// overlay の正規化座標 (0..1) → base の正規化座標 (0..1) の射影変換（9要素・行優先）。
  final List<double> homography;

  /// 一致したと判断できた特徴点の数。多いほど確からしい。
  final int inliers;

  const FeatureMatch(this.homography, this.inliers);
}

/// 特徴点をたよりに 2 枚の写真の位置合わせを求める。
///
/// 紙の四隅は、拡大して撮るとはみ出してしまう。一方で「文字の角」「線の交差」
/// といった特徴点は、拡大しても必ず写っている。ここでは
///   1. 大きさを変えながら（ピラミッド）特徴点を拾い、
///   2. その点のまわりを「拡大率に依らない正規化パッチ」にして比べ
///   3. 対応点を RANSAC で選び直して射影変換を当てはめる
/// という手順で、拡大・回転・遠近のずれに強い位置合わせを行う。
///
/// 対応点が足りなければ null を返す。
Future<FeatureMatch?> matchByFeatures(
  ui.Image base,
  ui.Image overlay, {
  List<Offset>? baseQuad,
}) async {
  final b0 = await _grayImage(base, 480);
  final o0 = await _grayImage(overlay, 480);
  if (b0 == null || o0 == null) return null;

  // 名刺の四隅が分かっているときは、その内側だけで特徴点を拾う。
  // 机の汚れや木目は「特徴点らしく」見えるくせに、重ね写真には
  // 写っていないので、混ぜると誤対応だらけになってしまう。
  List<_Keypoint> onlyInside(List<_Keypoint> ks, List<Offset>? quad) {
    if (quad == null) return ks;
    final out = <_Keypoint>[];
    for (final k in ks) {
      if (_insideQuadLocal(quad, k.x, k.y)) out.add(k);
    }
    return out;
  }

  final baseKeys = onlyInside(_collectKeypoints(b0), baseQuad);
  final overlayKeys = _collectKeypoints(o0);
  if (baseKeys.length < 12 || overlayKeys.length < 12) return null;

  final matches = _matchDescriptors(baseKeys, overlayKeys);
  if (matches.length < 8) return null;

  return _ransacHomography(matches);
}

/// 凸四角形の内側かどうか（feature_match 内で使う簡易版）
bool _insideQuadLocal(List<Offset> q, double u, double v) {
  if (q.length != 4) return true;
  var pos = 0;
  var neg = 0;
  for (var i = 0; i < 4; i++) {
    final a = q[i];
    final c = q[(i + 1) % 4];
    final cross = (c.dx - a.dx) * (v - a.dy) - (c.dy - a.dy) * (u - a.dx);
    if (cross > 0) pos++;
    if (cross < 0) neg++;
  }
  return pos == 0 || neg == 0;
}

// ---------------------------------------------------------------- グレー画像

class _Img {
  final int w;
  final int h;
  final Float32List d;
  _Img(this.w, this.h, this.d);

  double at(int x, int y) {
    final cx = x.clamp(0, w - 1);
    final cy = y.clamp(0, h - 1);
    return d[cy * w + cx];
  }

  /// 双線形補間
  double sample(double x, double y) {
    final x0 = x.floor();
    final y0 = y.floor();
    final fx = x - x0;
    final fy = y - y0;
    return at(x0, y0) * (1 - fx) * (1 - fy) +
        at(x0 + 1, y0) * fx * (1 - fy) +
        at(x0, y0 + 1) * (1 - fx) * fy +
        at(x0 + 1, y0 + 1) * fx * fy;
  }
}

Future<_Img?> _grayImage(ui.Image src, int maxDim) async {
  final s = maxDim / math.max(src.width, src.height);
  final w = math.max(16, (src.width * s).round());
  final h = math.max(16, (src.height * s).round());

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    src,
    Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final pic = recorder.endRecording();
  final small = await pic.toImage(w, h);
  final bytes = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (bytes == null) return null;
  final raw = bytes.buffer.asUint8List();

  final n = w * h;
  final lum = Float32List(n);
  for (var i = 0; i < n; i++) {
    final p = i * 4;
    lum[i] = 0.299 * raw[p] + 0.587 * raw[p + 1] + 0.114 * raw[p + 2];
  }
  return _Img(w, h, lum);
}

/// 1/n 倍に縮小する（双線形で読み、画素の格子に合わせる）。
/// 2 倍刻みだと途中の大きさ（例: 5 倍）が段と段の中間に落ちて
/// 一致しなくなるので、√2 刻みで細かく拾えるようにしてある。
_Img _downsampleBy(_Img s, double ratio) {
  final w = math.max(8, (s.w / ratio).round());
  final h = math.max(8, (s.h / ratio).round());
  final out = Float32List(w * h);
  for (var y = 0; y < h; y++) {
    final sy = (y + 0.5) * ratio - 0.5;
    for (var x = 0; x < w; x++) {
      final sx = (x + 0.5) * ratio - 0.5;
      out[y * w + x] = s.sample(sx, sy);
    }
  }
  return _Img(w, h, out);
}

Float32List _boxBlur(Float32List src, int w, int h, int r) {
  if (r <= 0) return Float32List.fromList(src);
  final tmp = Float32List(w * h);
  final out = Float32List(w * h);
  final rr = math.min(r, math.min(w, h) - 1);
  for (var y = 0; y < h; y++) {
    final row = y * w;
    var sum = 0.0;
    var cnt = 0;
    for (var x = -rr; x <= rr; x++) {
      sum += src[row + x.clamp(0, w - 1)];
      cnt++;
    }
    for (var x = 0; x < w; x++) {
      tmp[row + x] = sum / cnt;
      sum += src[row + (x + rr + 1).clamp(0, w - 1)] -
          src[row + (x - rr).clamp(0, w - 1)];
    }
  }
  for (var x = 0; x < w; x++) {
    var sum = 0.0;
    var cnt = 0;
    for (var y = -rr; y <= rr; y++) {
      sum += tmp[y.clamp(0, h - 1) * w + x];
      cnt++;
    }
    for (var y = 0; y < h; y++) {
      out[y * w + x] = sum / cnt;
      sum += tmp[(y + rr + 1).clamp(0, h - 1) * w + x] -
          tmp[(y - rr).clamp(0, h - 1) * w + x];
    }
  }
  return out;
}

// ---------------------------------------------------------------- 特徴点

class _Keypoint {
  /// 正規化座標 (0..1)
  final double x;
  final double y;
  final Float32List desc;
  _Keypoint(this.x, this.y, this.desc);
}

/// 大きさを変えながら特徴点を拾い、それぞれに「拡大率に依らない」記述子を作る。
List<_Keypoint> _collectKeypoints(_Img img) {
  final all = <_Keypoint>[];
  var level = img;
  var factor = 1.0; // ピラミッドで何倍に縮んだか

  const step = 1.41421356; // √2 刻み
  while (math.min(level.w, level.h) >= 48) {
    all.addAll(_keypointsAtLevel(level, factor));
    level = _downsampleBy(level, step);
    factor *= step;
  }
  // 特徴の強い順に上位だけ残す
  if (all.length > 420) {
    all.sort((a, b) => _strength(b).compareTo(_strength(a)));
    return all.sublist(0, 420);
  }
  return all;
}

double _strength(_Keypoint k) {
  var v = 0.0;
  for (final e in k.desc) {
    v += e.abs();
  }
  return v;
}

List<_Keypoint> _keypointsAtLevel(_Img g, double factor) {
  final w = g.w, h = g.h;
  final n = w * h;
  final gx = Float32List(n);
  final gy = Float32List(n);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final xm = x > 0 ? x - 1 : x;
      final xp = x < w - 1 ? x + 1 : x;
      final ym = y > 0 ? y - 1 : y;
      final yp = y < h - 1 ? y + 1 : y;
      final i = y * w + x;
      gx[i] = (g.at(xp, y) - g.at(xm, y)) * 0.5;
      gy[i] = (g.at(x, yp) - g.at(x, ym)) * 0.5;
    }
  }

  // ミーン・シフト型の角らしさ（Harris の簡略版）
  final ixx = Float32List(n);
  final iyy = Float32List(n);
  final ixy = Float32List(n);
  for (var i = 0; i < n; i++) {
    ixx[i] = gx[i] * gx[i];
    iyy[i] = gy[i] * gy[i];
    ixy[i] = gx[i] * gy[i];
  }
  final sxx = _boxBlur(ixx, w, h, 2);
  final syy = _boxBlur(iyy, w, h, 2);
  final sxy = _boxBlur(ixy, w, h, 2);

  final resp = Float32List(n);
  var maxResp = 0.0;
  for (var i = 0; i < n; i++) {
    final tr = sxx[i] + syy[i];
    final det = sxx[i] * syy[i] - sxy[i] * sxy[i];
    final v = tr > 1e-6 ? det / (tr + 1e-6) : 0.0;
    resp[i] = v;
    if (v > maxResp) maxResp = v;
  }
  if (maxResp <= 0) return const [];

  final thresh = maxResp * 0.02;
  final mag = Float32List(n);
  for (var i = 0; i < n; i++) {
    mag[i] = math.sqrt(gx[i] * gx[i] + gy[i] * gy[i]);
  }
  final magBlur = _boxBlur(mag, w, h, 1);
  final pad = 12;
  final keys = <_Keypoint>[];

  for (var y = pad; y < h - pad; y++) {
    for (var x = pad; x < w - pad; x++) {
      final i = y * w + x;
      final v = resp[i];
      if (v < thresh) continue;
      // 3x3 の局所最大だけ残す
      var isMax = true;
      for (var dy = -2; dy <= 2 && isMax; dy++) {
        for (var dx = -2; dx <= 2; dx++) {
          if (dx == 0 && dy == 0) continue;
          final j = (y + dy) * w + (x + dx);
          if (resp[j] > v) {
            isMax = false;
            break;
          }
        }
      }
      if (!isMax) continue;

      final desc = _describe(magBlur, x, y, w, h);
      if (desc == null) continue;
      keys.add(_Keypoint((x + 0.5) / w, (y + 0.5) / h, desc));
    }
  }
  return keys;
}

/// 特徴点のまわりを「向きをそろえた 10x10 の模様」にして表す。
/// ピラミッドの各段で同じ大きさ（12 画素ぶん）で切り出すので、
/// 拡大率が違っても同じ模様になり、比べられる。
Float32List? _describe(Float32List mag, int cx, int cy, int w, int h) {
  const radius = 11.0;
  const grid = 10;
  if (cx - radius < 1 || cy - radius < 1) return null;
  if (cx + radius > w - 2 || cy + radius > h - 2) return null;

  // 主たる向き（勾配の向きの最頻値）
  final hist = Float64List(36);
  for (var dy = -10; dy <= 10; dy += 2) {
    for (var dx = -10; dx <= 10; dx += 2) {
      final x = cx + dx;
      final y = cy + dy;
      final i = y * w + x;
      final gxv = mag[i + 1] - mag[i - 1];
      final gyv = mag[i + w] - mag[i - w];
      final a = math.atan2(gyv, gxv);
      final b = ((a + math.pi) / (2 * math.pi) * 36).floor() % 36;
      hist[b] += mag[i];
    }
  }
  var bestBin = 0;
  var bestVal = -1.0;
  for (var i = 0; i < 36; i++) {
    if (hist[i] > bestVal) {
      bestVal = hist[i];
      bestBin = i;
    }
  }
  final angle = (bestBin + 0.5) / 36 * 2 * math.pi - math.pi;
  final ca = math.cos(angle);
  final sa = math.sin(angle);

  final out = Float32List(grid * grid);
  var mean = 0.0;
  var k = 0;
  for (var j = 0; j < grid; j++) {
    final oy = (j / (grid - 1) * 2 - 1) * radius;
    for (var i = 0; i < grid; i++) {
      final ox = (i / (grid - 1) * 2 - 1) * radius;
      final rx = ox * ca - oy * sa;
      final ry = ox * sa + oy * ca;
      final v = _bilinear(mag, w, h, cx + rx, cy + ry);
      out[k++] = v;
      mean += v;
    }
  }
  mean /= out.length;
  var norm = 0.0;
  for (var i = 0; i < out.length; i++) {
    final d = out[i] - mean;
    out[i] = d;
    norm += d * d;
  }
  if (norm < 1e-9) return null;
  norm = math.sqrt(norm);
  for (var i = 0; i < out.length; i++) {
    out[i] /= norm;
  }
  return out;
}

Offset _applyH(List<double> h, Offset p) {
  final w = h[6] * p.dx + h[7] * p.dy + 1.0;
  if (w.abs() < 1e-12) return p;
  return Offset(
    (h[0] * p.dx + h[1] * p.dy + h[2]) / w,
    (h[3] * p.dx + h[4] * p.dy + h[5]) / w,
  );
}

double _bilinear(Float32List a, int w, int h, double x, double y) {
  final x0 = x.floor();
  final y0 = y.floor();
  final fx = x - x0;
  final fy = y - y0;
  double at(int px, int py) => a[py.clamp(0, h - 1) * w + px.clamp(0, w - 1)];
  return at(x0, y0) * (1 - fx) * (1 - fy) +
      at(x0 + 1, y0) * fx * (1 - fy) +
      at(x0, y0 + 1) * (1 - fx) * fy +
      at(x0 + 1, y0 + 1) * fx * fy;
}

// ---------------------------------------------------------------- 対応付け

class _Match {
  final Offset src; // overlay 上の点
  final Offset dst; // base 上の点

  /// 記述子の似具合（1 が完全一致）。RANSAC で引く順番に使う。
  final double score;
  _Match(this.src, this.dst, this.score);
}

List<_Match> _matchDescriptors(
  List<_Keypoint> baseKeys,
  List<_Keypoint> overlayKeys,
) {
  final out = <_Match>[];
  final dim = baseKeys.first.desc.length;

  for (final bk in baseKeys) {
    var best = -2.0;
    var second = -2.0;
    var bestIdx = -1;
    for (var i = 0; i < overlayKeys.length; i++) {
      final od = overlayKeys[i].desc;
      if (od.length != dim) continue;
      var dot = 0.0;
      for (var k = 0; k < dim; k++) {
        dot += bk.desc[k] * od[k];
      }
      if (dot > best) {
        second = best;
        best = dot;
        bestIdx = i;
      } else if (dot > second) {
        second = dot;
      }
    }
    if (bestIdx < 0) continue;
    // 1番手と2番手に差がない＝あいまいなので使わない
    if (best < 0.60) continue;
    if (best - second < 0.06) continue;
    final ok = overlayKeys[bestIdx];
    out.add(_Match(Offset(ok.x, ok.y), Offset(bk.x, bk.y), best));
  }
  // 似具合の良い順に並べ替える（あいまいな対応を後ろへ）
  out.sort((a, b) => b.score.compareTo(a.score));
  return out;
}

// ---------------------------------------------------------------- RANSAC

/// 「紙全体がまともな四角形に写るか」を確かめる。
///
/// 数学的に行列が作れても、4 点がぜんぶ同じ所に潰れる解など、
/// 絵にならない当てはまりは RANSAC で高得点になってしまう。
/// そんな解を採用しないための検査。
bool _isSaneHomography(List<double> h) {
  final p = [
    _applyH(h, const Offset(0, 0)),
    _applyH(h, const Offset(1, 0)),
    _applyH(h, const Offset(1, 1)),
    _applyH(h, const Offset(0, 1)),
  ];
  var area = 0.0;
  for (var i = 0; i < 4; i++) {
    final a = p[i];
    final b = p[(i + 1) % 4];
    area += a.dx * b.dy - b.dx * a.dy;
  }
  area = area.abs() * 0.5;
  if (!area.isFinite || area < 0.10) return false;
  // 縦横とも、つぶれずにある程度の幅を持っているか
  var minX = double.infinity, maxX = -double.infinity;
  var minY = double.infinity, maxY = -double.infinity;
  for (final q in p) {
    minX = math.min(minX, q.dx);
    maxX = math.max(maxX, q.dx);
    minY = math.min(minY, q.dy);
    maxY = math.max(maxY, q.dy);
  }
  if (maxX - minX < 0.15 || maxY - minY < 0.15) return false;
  // 4 点が同じ向きに（反転せず）回っているか
  var pos = 0, neg = 0;
  for (var i = 0; i < 4; i++) {
    final a = p[i];
    final b = p[(i + 1) % 4];
    final c = p[(i + 2) % 4];
    final cross = (b.dx - a.dx) * (c.dy - b.dy) - (b.dy - a.dy) * (c.dx - b.dx);
    if (cross > 1e-9) pos++;
    if (cross < -1e-9) neg++;
  }
  return pos == 4 || neg == 4;
}

FeatureMatch? _ransacHomography(List<_Match> matches) {
  final rnd = math.Random(20240918);
  var bestH = <double>[];
  var bestCount = 0;

  final n = matches.length;
  // 対応点は「似具合の良い順」に並んでいる。
  // 正解の対応は数が少ないので、上位を重点的に引いて当たりを増やす。
  int pick() {
    if (rnd.nextDouble() < 0.75) {
      final top = math.max(4, (n * 0.45).ceil()).clamp(4, n);
      return rnd.nextInt(top);
    }
    return rnd.nextInt(n);
  }

  for (var iter = 0; iter < 20000; iter++) {
    final idx = <int>{};
    var guard = 0;
    while (idx.length < 4 && guard < 64) {
      idx.add(pick());
      guard++;
    }
    if (idx.length < 4) continue;
    final list = idx.toList();
    final src = [for (final i in list) matches[i].src];
    final dst = [for (final i in list) matches[i].dst];

    final h = _homographyFrom4(src, dst);
    if (h == null) continue;

    var count = 0;
    for (final m in matches) {
      final p = _applyH(h, m.src);
      final dx = p.dx - m.dst.dx;
      final dy = p.dy - m.dst.dy;
      if (dx * dx + dy * dy < 0.035 * 0.035) count++;
    }
    if (count <= bestCount) continue;
    if (!_isSaneHomography(h)) continue;
    bestCount = count;
    bestH = h;
    if (count > 40) break;
  }

  if (bestCount < 8) return null;

  // 当てはまった点だけで当てはめ直す（精度を上げる）
  var h = bestH;
  for (var round = 0; round < 3; round++) {
    final inl = <_Match>[];
    for (final m in matches) {
      final p = _applyH(h, m.src);
      final dx = p.dx - m.dst.dx;
      final dy = p.dy - m.dst.dy;
      if (dx * dx + dy * dy < 0.035 * 0.035) inl.add(m);
    }
    if (inl.length < 8) break;
    final refined = _solveHomography(inl);
    if (refined == null) break;
    h = refined;
  }

  var inCount = 0;
  for (final m in matches) {
    final p = _applyH(h, m.src);
    final dx = p.dx - m.dst.dx;
    final dy = p.dy - m.dst.dy;
    if (dx * dx + dy * dy < 0.035 * 0.035) inCount++;
  }
  if (inCount < 8) return null;
  if (!_isSaneHomography(h)) return null;
  return FeatureMatch(h, inCount);
}

List<double>? _homographyFrom4(List<Offset> src, List<Offset> dst) {
  final m = homographyFromQuad(src, dst);
  final h = <double>[
    m[0], m[4], m[12],
    m[1], m[5], m[13],
    m[3], m[7], m[15],
  ];
  if (h.any((v) => !v.isFinite)) return null;
  final s = h[8];
  if (s.abs() < 1e-12) return null;
  for (var i = 0; i < 9; i++) {
    h[i] /= s;
  }
  return h;
}

/// たくさんの対応点から最小二乗で射影変換を求める。
List<double>? _solveHomography(List<_Match> matches) {
  final a = List.generate(8, (_) => List<double>.filled(8, 0.0));
  final b = List<double>.filled(8, 0.0);

  void add(int row, int col, double v) {
    a[row][col] += v;
  }

  for (final m in matches) {
    final x = m.src.dx, y = m.src.dy;
    final u = m.dst.dx, v = m.dst.dy;
    // 行1: (x, y, 1, 0,0,0, -xu, -yu) · h = u
    // 行2: (0,0,0, x, y, 1, -xv, -yv) · h = v
    final r1 = <double>[x, y, 1, 0, 0, 0, -x * u, -y * u];
    final r2 = <double>[0, 0, 0, x, y, 1, -x * v, -y * v];
    for (var i = 0; i < 8; i++) {
      for (var j = 0; j < 8; j++) {
        add(i, j, r1[i] * r1[j] + r2[i] * r2[j]);
      }
      b[i] += r1[i] * u + r2[i] * v;
    }
  }

  final sys = List.generate(8, (_) => List<double>.filled(9, 0.0));
  for (var i = 0; i < 8; i++) {
    for (var j = 0; j < 8; j++) {
      sys[i][j] = a[i][j];
    }
    sys[i][8] = b[i];
  }
  final sol = solveLinearSystem(sys, 8);
  if (sol.any((v) => !v.isFinite)) return null;
  return [...sol, 1.0];
}

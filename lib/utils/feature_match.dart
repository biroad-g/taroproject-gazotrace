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

/// 特徴点をたよりに 2 枚の写真の位置合わせを求める（SIFT 方式）。
///
/// 紙の四隅は、拡大して撮るとはみ出してしまう。一方で文字の点画は
/// 拡大しても必ず写っている。そこで
///   1. ぼかしの強さを少しずつ変えた画像の差（DoG）から、
///      「位置」と「大きさ」を持つ特徴点を拾い、
///   2. その大きさと向きに合わせた窓の勾配分布で点どうしを比べ、
///   3. RANSAC で矛盾のない対応だけを残して射影変換を当てはめる。
///
/// 対応点が足りなければ null を返す。
Future<FeatureMatch?> matchByFeatures(
  ui.Image base,
  ui.Image overlay, {
  List<Offset>? baseQuad,
}) async {
  final b0 = await _grayImage(base, 640);
  final o0 = await _grayImage(overlay, 640);
  if (b0 == null || o0 == null) return null;

  // 名刺の四隅が分かっているときは、その内側の点だけを使う。
  // 机の汚れなどは重ね写真に写っていないので、誤対応のもとになる。
  final baseKeys = _siftKeypoints(
    b0,
    keep: baseQuad == null
        ? null
        : (u, v) => _insideQuadLocal(baseQuad, u, v),
  );
  final overlayKeys = _siftKeypoints(o0);
  if (baseKeys.length < 12 || overlayKeys.length < 12) return null;

  final matches = _matchDescriptors(baseKeys, overlayKeys);
  if (matches.length < _minInliers) return null;

  return _ransacHomography(matches);
}

const int _minInliers = 10;

/// RANSAC で「当てはまる」とみなす距離（base の正規化座標）
const double _inlierDist = 0.01;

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

// ---------------------------------------------------------------- 特徴点 (SIFT)

class _Keypoint {
  /// 正規化座標 (0..1)
  final double x;
  final double y;
  final double strength;
  final Float32List desc;
  _Keypoint(this.x, this.y, this.strength, this.desc);
}

const int _intervals = 3;
const double _sigma0 = 1.6;
const int _maxKeys = 1500;

_Img _gaussian(_Img s, double sigma) {
  final r = math.max(1, (sigma * 3).ceil());
  final k = Float64List(2 * r + 1);
  var sum = 0.0;
  for (var i = -r; i <= r; i++) {
    k[i + r] = math.exp(-i * i / (2 * sigma * sigma));
    sum += k[i + r];
  }
  for (var i = 0; i < k.length; i++) {
    k[i] /= sum;
  }
  final w = s.w, h = s.h;
  final tmp = Float32List(w * h);
  final out = Float32List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var v = 0.0;
      for (var i = -r; i <= r; i++) {
        final xx = x + i < 0 ? 0 : (x + i >= w ? w - 1 : x + i);
        v += k[i + r] * s.d[y * w + xx];
      }
      tmp[y * w + x] = v;
    }
  }
  for (var y = 0; y < h; y++) {
    for (var i = -r; i <= r; i++) {
      final yy = y + i < 0 ? 0 : (y + i >= h ? h - 1 : y + i);
      final c = k[i + r];
      for (var x = 0; x < w; x++) {
        out[y * w + x] += c * tmp[yy * w + x];
      }
    }
  }
  return _Img(w, h, out);
}

_Img _half(_Img s) {
  final w = s.w ~/ 2, h = s.h ~/ 2;
  final out = Float32List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      out[y * w + x] = s.d[2 * y * s.w + 2 * x];
    }
  }
  return _Img(w, h, out);
}

List<_Keypoint> _siftKeypoints(_Img img, {bool Function(double, double)? keep}) {
  final keys = <_Keypoint>[];
  final unit = Float32List(img.d.length);
  for (var i = 0; i < unit.length; i++) {
    unit[i] = img.d[i] / 255.0;
  }
  // 撮影像はすでに 0.5 画素ほどぼけているとみなして足りない分をかける
  var base = _gaussian(
    _Img(img.w, img.h, unit),
    math.sqrt(_sigma0 * _sigma0 - 0.25),
  );
  var octave = 1.0; // この段の 1 画素が元画像の何画素か

  while (math.min(base.w, base.h) >= 32) {
    final g = <_Img>[base];
    for (var i = 1; i < _intervals + 3; i++) {
      final prev = _sigma0 * math.pow(2, (i - 1) / _intervals);
      final next = _sigma0 * math.pow(2, i / _intervals);
      g.add(_gaussian(g.last, math.sqrt(next * next - prev * prev)));
    }
    final w = base.w, h = base.h;
    final dog = <Float32List>[];
    for (var i = 0; i < g.length - 1; i++) {
      final d = Float32List(w * h);
      for (var p = 0; p < d.length; p++) {
        d[p] = g[i + 1].d[p] - g[i].d[p];
      }
      dog.add(d);
    }
    for (var s = 1; s <= _intervals; s++) {
      for (var y = 5; y < h - 5; y++) {
        for (var x = 5; x < w - 5; x++) {
          final i = y * w + x;
          final v = dog[s][i];
          if (v.abs() < 0.008) continue;
          if (!_isExtremum(dog, s, i, w, v)) continue;

          // 画素より細かい位置へ補正する
          final d = dog[s];
          final dx = (d[i + 1] - d[i - 1]) * 0.5;
          final dy = (d[i + w] - d[i - w]) * 0.5;
          final dxx = d[i + 1] + d[i - 1] - 2 * v;
          final dyy = d[i + w] + d[i - w] - 2 * v;
          final dxy =
              (d[i + w + 1] - d[i + w - 1] - d[i - w + 1] + d[i - w - 1]) *
                  0.25;
          final det = dxx * dyy - dxy * dxy;
          // 線の上の点（位置が定まらない）は捨てる
          final tr = dxx + dyy;
          if (det <= 0 || tr * tr / det >= 12.1) continue;
          final ox = (-(dyy * dx - dxy * dy) / det).clamp(-0.6, 0.6);
          final oy = (-(dxx * dy - dxy * dx) / det).clamp(-0.6, 0.6);

          final u = ((x + ox) * octave + 0.5) / img.w;
          final t = ((y + oy) * octave + 0.5) / img.h;
          if (keep != null && !keep(u, t)) continue;

          final sigma = _sigma0 * math.pow(2, s / _intervals).toDouble();
          for (final angle in _orientations(g[s], x, y, sigma)) {
            final desc = _describe(g[s], x + ox, y + oy, sigma, angle);
            if (desc != null) keys.add(_Keypoint(u, t, v.abs(), desc));
          }
        }
      }
    }
    base = _half(g[_intervals]);
    octave *= 2;
  }
  if (keys.length > _maxKeys) {
    keys.sort((a, b) => b.strength.compareTo(a.strength));
    return keys.sublist(0, _maxKeys);
  }
  return keys;
}

bool _isExtremum(List<Float32List> dog, int s, int i, int w, double v) {
  for (var ds = -1; ds <= 1; ds++) {
    final d = dog[s + ds];
    for (var dy = -w; dy <= w; dy += w) {
      for (var dx = -1; dx <= 1; dx++) {
        if (ds == 0 && dy == 0 && dx == 0) continue;
        final n = d[i + dy + dx];
        if (v > 0 ? n >= v : n <= v) return false;
      }
    }
  }
  return true;
}

/// 点のまわりの勾配の向きから、主な向き（最大 2 つ程度）を求める。
List<double> _orientations(_Img g, int cx, int cy, double sigma) {
  final ws = 1.5 * sigma;
  final r = (3 * ws).round();
  final hist = Float64List(36);
  for (var dy = -r; dy <= r; dy++) {
    for (var dx = -r; dx <= r; dx++) {
      final x = cx + dx, y = cy + dy;
      if (x < 1 || y < 1 || x >= g.w - 1 || y >= g.h - 1) continue;
      final i = y * g.w + x;
      final gx = g.d[i + 1] - g.d[i - 1];
      final gy = g.d[i + g.w] - g.d[i - g.w];
      final m = math.sqrt(gx * gx + gy * gy);
      final b = (math.atan2(gy, gx) / (2 * math.pi) * 36).round() % 36;
      hist[b] += m * math.exp(-(dx * dx + dy * dy) / (2 * ws * ws));
    }
  }
  for (var it = 0; it < 4; it++) {
    final c = Float64List.fromList(hist);
    for (var i = 0; i < 36; i++) {
      hist[i] = (c[(i + 35) % 36] + c[i] + c[(i + 1) % 36]) / 3;
    }
  }
  var peak = 0.0;
  for (final v in hist) {
    if (v > peak) peak = v;
  }
  final out = <double>[];
  for (var i = 0; i < 36; i++) {
    final l = hist[(i + 35) % 36], c = hist[i], n = hist[(i + 1) % 36];
    if (c > l && c > n && c >= 0.8 * peak) {
      final off = 0.5 * (l - n) / (l - 2 * c + n);
      out.add((i + off) / 36 * 2 * math.pi);
    }
  }
  return out;
}

/// 4x4 の区画 × 8 方向の勾配分布（128 次元）。
/// 窓の大きさと向きを特徴点に合わせるので、拡大や回転に左右されない。
Float32List? _describe(
  _Img g,
  double px,
  double py,
  double sigma,
  double angle,
) {
  final cell = 3.0 * sigma;
  final r = (cell * 2.5 * math.sqrt2).round();
  final ca = math.cos(angle), sa = math.sin(angle);
  final out = Float32List(128);
  final cx = px.round(), cy = py.round();

  for (var dy = -r; dy <= r; dy++) {
    for (var dx = -r; dx <= r; dx++) {
      final x = cx + dx, y = cy + dy;
      if (x < 1 || y < 1 || x >= g.w - 1 || y >= g.h - 1) continue;
      final rx = (ca * (x - px) + sa * (y - py)) / cell;
      final ry = (-sa * (x - px) + ca * (y - py)) / cell;
      final bx = rx + 1.5, by = ry + 1.5;
      if (bx <= -1 || bx >= 4 || by <= -1 || by >= 4) continue;
      final i = y * g.w + x;
      final gx = g.d[i + 1] - g.d[i - 1];
      final gy = g.d[i + g.w] - g.d[i - g.w];
      final m = math.sqrt(gx * gx + gy * gy) *
          math.exp(-(rx * rx + ry * ry) / 8);
      var bo = (math.atan2(gy, gx) - angle) / (2 * math.pi) * 8;
      bo -= (bo / 8).floorToDouble() * 8;

      final ix = bx.floor(), iy = by.floor(), io = bo.floor();
      final fx = bx - ix, fy = by - iy, fo = bo - io;
      for (var a = 0; a < 2; a++) {
        final yy = iy + a;
        if (yy < 0 || yy > 3) continue;
        for (var b = 0; b < 2; b++) {
          final xx = ix + b;
          if (xx < 0 || xx > 3) continue;
          final wxy = m * (a == 0 ? 1 - fy : fy) * (b == 0 ? 1 - fx : fx);
          final at = (yy * 4 + xx) * 8;
          out[at + io % 8] += wxy * (1 - fo);
          out[at + (io + 1) % 8] += wxy * fo;
        }
      }
    }
  }

  double normalize() {
    var n = 0.0;
    for (final v in out) {
      n += v * v;
    }
    n = math.sqrt(n);
    if (n > 1e-9) {
      for (var i = 0; i < out.length; i++) {
        out[i] /= n;
      }
    }
    return n;
  }

  if (normalize() < 1e-9) return null;
  // 照明の偏りで一部だけ大きくなった値を抑える
  for (var i = 0; i < out.length; i++) {
    if (out[i] > 0.2) out[i] = 0.2;
  }
  normalize();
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
    //（単位ベクトルの距離の比が 0.85 未満のものだけ残す）
    if (1 - best >= 0.7225 * (1 - second)) continue;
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
  if (!area.isFinite || area < 0.02) return false;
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
      if (dx * dx + dy * dy < _inlierDist * _inlierDist) count++;
    }
    if (count <= bestCount) continue;
    if (!_isSaneHomography(h)) continue;
    bestCount = count;
    bestH = h;
    if (count > 60) break;
  }

  if (bestCount < _minInliers) return null;

  // 当てはまった点だけで当てはめ直す（精度を上げる）
  var h = bestH;
  for (var round = 0; round < 3; round++) {
    final inl = <_Match>[];
    for (final m in matches) {
      final p = _applyH(h, m.src);
      final dx = p.dx - m.dst.dx;
      final dy = p.dy - m.dst.dy;
      if (dx * dx + dy * dy < _inlierDist * _inlierDist) inl.add(m);
    }
    if (inl.length < 8) break;
    final refined = _solveHomography(inl);
    if (refined == null) break;
    h = refined;
  }

  // 同じ場所の点は 1 つと数える（向き違いの重複や 1 点への集中を除く）
  final srcSeen = <String>{};
  final dstSeen = <String>{};
  var inCount = 0;
  for (final m in matches) {
    final p = _applyH(h, m.src);
    final dx = p.dx - m.dst.dx;
    final dy = p.dy - m.dst.dy;
    if (dx * dx + dy * dy >= _inlierDist * _inlierDist) continue;
    final sk = '${(m.src.dx * 160).round()},${(m.src.dy * 160).round()}';
    final dk = '${(m.dst.dx * 320).round()},${(m.dst.dy * 320).round()}';
    if (srcSeen.contains(sk) || dstSeen.contains(dk)) continue;
    srcSeen.add(sk);
    dstSeen.add(dk);
    inCount++;
  }
  if (inCount < _minInliers) return null;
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

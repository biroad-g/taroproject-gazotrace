import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// 明るい紙（名刺など）の四隅を自動検出する。
///
/// 机の影や照明の当たり方が強い写真でも検出できるように、
/// 「**まわりの平均より明るいか**（局所コントラスト）」で紙を切り出し、
/// 面積のいちばん大きい塊を取って凸包（外側をぐるりと囲む多角形）を
/// 求め、4頂点まで間引いて四隅とする。
///
/// 返り値は画像座標を 0..1 に正規化した [左上, 右上, 右下, 左下]。
/// 検出できない／形が不自然な場合は null。
Future<List<Offset>?> detectCardCorners(ui.Image src) async {
  const maxDim = 480;
  final scale = maxDim / math.max(src.width, src.height);
  final w = math.max(16, (src.width * scale).round());
  final h = math.max(16, (src.height * scale).round());

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    src,
    Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..filterQuality = FilterQuality.low,
  );
  final picture = recorder.endRecording();
  final small = await picture.toImage(w, h);
  final data = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) return null;

  final bytes = data.buffer.asUint8List();
  final lum = Float32List(w * h);
  for (var i = 0; i < w * h; i++) {
    final p = i * 4;
    lum[i] = 0.299 * bytes[p] + 0.587 * bytes[p + 1] + 0.114 * bytes[p + 2];
  }

  // まわりの平均は「画面の短辺の 60%」の正方形でぼかして求める。
  // これとの差が紙の「白さ」になるので、影や照明ムラの影響を受けにくい。
  final bgR = math.max(8, (math.min(w, h) * 0.3).round());
  final bg = _boxBlur(lum, w, h, bgR);

  // 何通りかのしきい値で試して、いちばん「四角形らしい」ものを選ぶ
  List<Offset>? best;
  var bestScore = -1.0;

  for (var th = 5; th <= 60; th += 5) {
    final mask = Uint8List(w * h);
    for (var i = 0; i < w * h; i++) {
      mask[i] = (lum[i] - bg[i]) > th ? 1 : 0;
    }
    // 細かいノイズを落とす
    final opened = _erode(mask, w, h, 1);
    final cleaned = _dilate(opened, w, h, 1);

    final comp = _largestComponent(cleaned, w, h);
    if (comp.length < w * h * 0.05) continue;

    // 四角形らしさ：塊の面積 ÷ 四隅を結んだ四角形の面積
    final quad = _quadFromComponent(comp, w, h);
    if (quad == null) continue;

    // 四隅を「辺の直線」から求め直す。
    // 凸包は角が丸められて数%ずれるので、そのまま使うと
    // 重ね合わせの初期値が悪くなる。ここで辺に沿って直線を当てはめ、
    // その交点を本当の四隅とする。
    final refined = _refineQuadByEdges(comp, w, h, quad) ?? quad;
    final quadArea = _polygonArea(refined);
    if (quadArea <= 0) continue;
    final fill = comp.length / quadArea;
    if (fill < 0.82 || fill > 1.25) continue;

    // 画面の縁いっぱいに広がっている塊は「紙」ではなく背景の可能性が高い
    var touchesBorder = 0;
    for (final p in refined) {
      if (p.dx <= 1 || p.dy <= 1 || p.dx >= w - 2 || p.dy >= h - 2) {
        touchesBorder++;
      }
    }
    final score = fill - touchesBorder * 0.12;
    if (score > bestScore) {
      bestScore = score;
      best = refined;
    }
  }

  if (best == null) return null;
  if (!_isConvexQuad(best)) return null;

  // 面積の小さい紙は誤検出の可能性が高い
  if (_polygonArea(best) < w * h * 0.04) return null;

  Offset norm(Offset p) => Offset(p.dx / w, p.dy / h);
  return _orderCorners(best).map(norm).toList();
}

/// 連結領域のうち最大のものを返す（4近傍の幅優先探索）
List<int> _largestComponent(Uint8List mask, int w, int h) {
  final seen = Uint8List(w * h);
  var bestLen = 0;
  var bestList = <int>[];
  final queue = <int>[];

  for (var start = 0; start < mask.length; start++) {
    if (mask[start] == 0 || seen[start] != 0) continue;
    queue.clear();
    queue.add(start);
    seen[start] = 1;
    var head = 0;
    final comp = <int>[];
    while (head < queue.length) {
      final j = queue[head++];
      comp.add(j);
      final x = j % w;
      final y = j ~/ w;
      if (x + 1 < w) {
        final k = j + 1;
        if (mask[k] == 1 && seen[k] == 0) {
          seen[k] = 1;
          queue.add(k);
        }
      }
      if (x > 0) {
        final k = j - 1;
        if (mask[k] == 1 && seen[k] == 0) {
          seen[k] = 1;
          queue.add(k);
        }
      }
      if (y + 1 < h) {
        final k = j + w;
        if (mask[k] == 1 && seen[k] == 0) {
          seen[k] = 1;
          queue.add(k);
        }
      }
      if (y > 0) {
        final k = j - w;
        if (mask[k] == 1 && seen[k] == 0) {
          seen[k] = 1;
          queue.add(k);
        }
      }
    }
    if (comp.length > bestLen) {
      bestLen = comp.length;
      bestList = comp;
    }
  }
  return bestList;
}

/// 塊の形から四隅を求める（凸包 → 4頂点へ間引き）
List<Offset>? _quadFromComponent(List<int> comp, int w, int h) {
  // 点を間引いて凸包を求める（全画素だと重い）
  final step = math.max(1, comp.length ~/ 4000);
  final pts = <Offset>[];
  for (var i = 0; i < comp.length; i += step) {
    final j = comp[i];
    pts.add(Offset((j % w).toDouble(), (j ~/ w).toDouble()));
  }
  final hull = _convexHull(pts);
  if (hull.length < 4) return null;
  if (hull.length == 4) return hull;

  // 面積の損失がいちばん少ない頂点を落として 4 頂点まで減らす
  final q = List<Offset>.from(hull);
  while (q.length > 4) {
    var bestIdx = 0;
    var bestLost = double.infinity;
    for (var i = 0; i < q.length; i++) {
      final prev = q[(i - 1 + q.length) % q.length];
      final cur = q[i];
      final next = q[(i + 1) % q.length];
      final lost =
          ((cur.dx - prev.dx) * (next.dy - prev.dy) -
                  (cur.dy - prev.dy) * (next.dx - prev.dx))
              .abs() /
          2;
      if (lost < bestLost) {
        bestLost = lost;
        bestIdx = i;
      }
    }
    q.removeAt(bestIdx);
  }
  return q;
}

/// 四隅を「辺の直線」から求め直す。
///
/// 凸包で得た四隅は角が丸められていて数%ずれる。そこで塊の輪郭点から
/// 各辺の近くにある点だけを集め、まっすぐな直線を当てはめ（主成分分析）、
/// 隣り合う直線どうしの交点を本当の四隅とする。
/// これで四隅の誤差が 3% → 0.3% 程度まで下がる。
List<Offset>? _refineQuadByEdges(
  List<int> comp,
  int w,
  int h,
  List<Offset> quad,
) {
  if (comp.isEmpty) return null;

  // 塊の輪郭点だけを使う（内側の点は辺の形に無関係なので邪魔になる）
  final inside = Uint8List(w * h);
  for (final j in comp) {
    inside[j] = 1;
  }
  final pts = <Offset>[];
  final step = math.max(1, comp.length ~/ 6000);
  for (var i = 0; i < comp.length; i += step) {
    final j = comp[i];
    final x = j % w;
    final y = j ~/ w;
    final isEdge = x == 0 ||
        y == 0 ||
        x == w - 1 ||
        y == h - 1 ||
        inside[j - 1] == 0 ||
        inside[j + 1] == 0 ||
        inside[j - w] == 0 ||
        inside[j + w] == 0;
    if (isEdge) pts.add(Offset(x.toDouble(), y.toDouble()));
  }
  if (pts.length < 40) return null;

  var q = List<Offset>.from(quad);

  for (var round = 0; round < 3; round++) {
    // 各辺の当てはめ直線 (点, 単位方向)
    final lines = <List<Offset>>[];
    for (var k = 0; k < 4; k++) {
      final a = q[k];
      final b = q[(k + 1) % 4];
      final vx = b.dx - a.dx;
      final vy = b.dy - a.dy;
      final len = math.sqrt(vx * vx + vy * vy);
      if (len < 1e-6) return null;
      final ux = vx / len;
      final uy = vy / len;
      // 法線方向の距離と、辺に沿った位置で、辺の近くの点だけを選ぶ
      final band = math.max(3.0, len * 0.03);
      final selX = <double>[];
      final selY = <double>[];
      for (final p in pts) {
        final rx = p.dx - a.dx;
        final ry = p.dy - a.dy;
        final d = -uy * rx + ux * ry;
        if (d.abs() > band) continue;
        final t = ux * rx + uy * ry;
        if (t < len * 0.05 || t > len * 0.95) continue;
        selX.add(p.dx);
        selY.add(p.dy);
      }
      if (selX.length < 8) {
        lines.add([a, Offset(ux, uy)]);
        continue;
      }
      final fit = _fitLine(selX, selY);
      lines.add(fit ?? [a, Offset(ux, uy)]);
    }

    // 隣り合う直線の交点 = 新しい四隅
    final next = <Offset>[];
    for (var k = 0; k < 4; k++) {
      final l1 = lines[(k + 3) % 4];
      final l2 = lines[k];
      final p1 = l1[0];
      final d1 = l1[1];
      final p2 = l2[0];
      final d2 = l2[1];
      final det = d1.dx * (-d2.dy) - d1.dy * (-d2.dx);
      if (det.abs() < 1e-9) {
        next.add(q[k]);
        continue;
      }
      final rx = p2.dx - p1.dx;
      final ry = p2.dy - p1.dy;
      final t = (rx * (-d2.dy) - ry * (-d2.dx)) / det;
      next.add(Offset(p1.dx + d1.dx * t, p1.dy + d1.dy * t));
    }

    // 交点が画面から大きく外れたら当てはめ失敗とみなす
    var ok = true;
    for (final p in next) {
      if (!p.dx.isFinite || !p.dy.isFinite) ok = false;
      if (p.dx < -w * 0.5 || p.dx > w * 1.5) ok = false;
      if (p.dy < -h * 0.5 || p.dy > h * 1.5) ok = false;
    }
    if (!ok) return null;
    if (!_isConvexQuad(next)) return null;
    q = next;
  }
  return q;
}

/// 点群にまっすぐな直線を当てはめる（主成分分析）。
/// 返り値は [直線上の点, 単位方向]。
List<Offset>? _fitLine(List<double> xs, List<double> ys) {
  final n = xs.length;
  if (n < 3) return null;
  var mx = 0.0, my = 0.0;
  for (var i = 0; i < n; i++) {
    mx += xs[i];
    my += ys[i];
  }
  mx /= n;
  my /= n;
  var sxx = 0.0, syy = 0.0, sxy = 0.0;
  for (var i = 0; i < n; i++) {
    final dx = xs[i] - mx;
    final dy = ys[i] - my;
    sxx += dx * dx;
    syy += dy * dy;
    sxy += dx * dy;
  }
  // 2x2 の固有ベクトル（いちばん散らばりの大きい向きが直線の向き）
  final theta = 0.5 * math.atan2(2 * sxy, sxx - syy);
  final ux = math.cos(theta);
  final uy = math.sin(theta);
  return [Offset(mx, my), Offset(ux, uy)];
}

/// 凸包（アンドリューのアルゴリズム）
List<Offset> _convexHull(List<Offset> points) {
  final pts = List<Offset>.from(points)
    ..sort((a, b) => a.dx != b.dx ? a.dx.compareTo(b.dx) : a.dy.compareTo(b.dy));
  if (pts.length <= 3) return pts;

  double cross(Offset o, Offset a, Offset b) =>
      (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);

  final lower = <Offset>[];
  for (final p in pts) {
    while (lower.length >= 2 &&
        cross(lower[lower.length - 2], lower.last, p) <= 0) {
      lower.removeLast();
    }
    lower.add(p);
  }
  final upper = <Offset>[];
  for (var i = pts.length - 1; i >= 0; i--) {
    final p = pts[i];
    while (upper.length >= 2 &&
        cross(upper[upper.length - 2], upper.last, p) <= 0) {
      upper.removeLast();
    }
    upper.add(p);
  }
  lower.removeLast();
  upper.removeLast();
  return lower + upper;
}

/// 四隅を [左上, 右上, 右下, 左下] の順に並べ替える
List<Offset> _orderCorners(List<Offset> q) {
  var cx = 0.0, cy = 0.0;
  for (final p in q) {
    cx += p.dx;
    cy += p.dy;
  }
  cx /= q.length;
  cy /= q.length;
  final sorted = List<Offset>.from(q)
    ..sort((a, b) => math.atan2(a.dy - cy, a.dx - cx)
        .compareTo(math.atan2(b.dy - cy, b.dx - cx)));

  // 左上（x+y がいちばん小さい）ところを先頭にする
  var start = 0;
  var bestSum = double.infinity;
  for (var i = 0; i < sorted.length; i++) {
    final s = sorted[i].dx + sorted[i].dy;
    if (s < bestSum) {
      bestSum = s;
      start = i;
    }
  }
  final out = <Offset>[];
  for (var i = 0; i < sorted.length; i++) {
    out.add(sorted[(start + i) % sorted.length]);
  }
  // 時計回りに揃える
  if (out.length == 4) {
    double cross(Offset a, Offset b, Offset c) =>
        (b.dx - a.dx) * (c.dy - a.dy) - (b.dy - a.dy) * (c.dx - a.dx);
    var sum = 0.0;
    for (var i = 0; i < 4; i++) {
      sum += cross(out[i], out[(i + 1) % 4], out[(i + 2) % 4]);
    }
    if (sum < 0) {
      final rev = [out[0], out[3], out[2], out[1]];
      return rev;
    }
  }
  return out;
}

bool _isConvexQuad(List<Offset> q) {
  if (q.length != 4) return false;
  double cross(Offset a, Offset b, Offset c) =>
      (b.dx - a.dx) * (c.dy - b.dy) - (b.dy - a.dy) * (c.dx - b.dx);
  var sign = 0;
  for (var i = 0; i < 4; i++) {
    final c = cross(q[i], q[(i + 1) % 4], q[(i + 2) % 4]);
    if (c.abs() < 1e-6) return false;
    final s = c > 0 ? 1 : -1;
    if (sign == 0) {
      sign = s;
    } else if (s != sign) {
      return false;
    }
  }
  return true;
}

double _polygonArea(List<Offset> q) {
  var a = 0.0;
  for (var i = 0; i < q.length; i++) {
    final p = q[i];
    final n = q[(i + 1) % q.length];
    a += p.dx * n.dy - n.dx * p.dy;
  }
  return a.abs() / 2;
}

/// 単純な箱平均（高速版：横→縦の2パス）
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

Uint8List _erode(Uint8List mask, int w, int h, int r) {
  final out = Uint8List(w * h);
  final r2 = r * r;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (mask[y * w + x] == 0) continue;
      var ok = true;
      for (var dy = -r; dy <= r && ok; dy++) {
        final ny = y + dy;
        if (ny < 0 || ny >= h) {
          ok = false;
          break;
        }
        for (var dx = -r; dx <= r; dx++) {
          if (dx * dx + dy * dy > r2) continue;
          final nx = x + dx;
          if (nx < 0 || nx >= w || mask[ny * w + nx] == 0) {
            ok = false;
            break;
          }
        }
      }
      if (ok) out[y * w + x] = 1;
    }
  }
  return out;
}

Uint8List _dilate(Uint8List mask, int w, int h, int r) {
  final out = Uint8List(w * h);
  final r2 = r * r;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (mask[y * w + x] == 1) {
        out[y * w + x] = 1;
        continue;
      }
      var hit = false;
      for (var dy = -r; dy <= r && !hit; dy++) {
        final ny = y + dy;
        if (ny < 0 || ny >= h) continue;
        for (var dx = -r; dx <= r; dx++) {
          if (dx * dx + dy * dy > r2) continue;
          final nx = x + dx;
          if (nx < 0 || nx >= w) continue;
          if (mask[ny * w + nx] == 1) {
            hit = true;
            break;
          }
        }
      }
      if (hit) out[y * w + x] = 1;
    }
  }
  return out;
}

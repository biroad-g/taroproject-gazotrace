import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:vector_math/vector_math_64.dart' show Matrix4;

/// 画像をキャンバスに「全体が収まるように」配置したときの矩形。
Rect containRect(Size imageSize, Size canvasSize) {
  if (imageSize.width <= 0 || imageSize.height <= 0) return Offset.zero & canvasSize;
  final imageAspect = imageSize.width / imageSize.height;
  final canvasAspect = canvasSize.width / canvasSize.height;
  double w;
  double h;
  if (imageAspect > canvasAspect) {
    w = canvasSize.width;
    h = w / imageAspect;
  } else {
    h = canvasSize.height;
    w = h * imageAspect;
  }
  return Rect.fromLTWH(
    (canvasSize.width - w) / 2,
    (canvasSize.height - h) / 2,
    w,
    h,
  );
}

/// 4点の対応 (src -> dst) から射影変換行列（ホモグラフィ）を作り Matrix4 で返す。
Matrix4 homographyFromQuad(List<Offset> src, List<Offset> dst) {
  final a = List.generate(8, (_) => List<double>.filled(9, 0.0));

  for (var i = 0; i < 4; i++) {
    final x = src[i].dx, y = src[i].dy;
    final u = dst[i].dx, v = dst[i].dy;
    final r0 = i * 2;
    final r1 = i * 2 + 1;
    a[r0][0] = x;
    a[r0][1] = y;
    a[r0][2] = 1;
    a[r0][6] = -x * u;
    a[r0][7] = -y * u;
    a[r0][8] = u;

    a[r1][3] = x;
    a[r1][4] = y;
    a[r1][5] = 1;
    a[r1][6] = -x * v;
    a[r1][7] = -y * v;
    a[r1][8] = v;
  }

  final h = _solveLinear(a);

  final m = Matrix4.identity();
  m[0] = h[0];
  m[4] = h[1];
  m[12] = h[2];
  m[1] = h[3];
  m[5] = h[4];
  m[13] = h[5];
  m[3] = h[6];
  m[7] = h[7];
  m[15] = 1.0;
  return m;
}

/// n 元連立一次方程式（拡大係数行列 n×n+1）をガウスの消去法で解く。
/// 解けない場合はゼロベクトルを返す。
List<double> solveLinearSystem(List<List<double>> m, int n) {
  return _solveLinear(m, n);
}

List<double> _solveLinear(List<List<double>> m, [int n = 8]) {
  for (var col = 0; col < n; col++) {
    var pivot = col;
    for (var r = col + 1; r < n; r++) {
      if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
    }
    if (m[pivot][col].abs() < 1e-12) continue;
    final tmp = m[col];
    m[col] = m[pivot];
    m[pivot] = tmp;

    final div = m[col][col];
    for (var c = col; c <= n; c++) {
      m[col][c] /= div;
    }
    for (var r = 0; r < n; r++) {
      if (r == col) continue;
      final f = m[r][col];
      if (f == 0) continue;
      for (var c = col; c <= n; c++) {
        m[r][c] -= f * m[col][c];
      }
    }
  }
  return [for (var i = 0; i < n; i++) m[i][n]];
}

/// 明るい紙（名刺など）の四隅を自動検出する。
/// 返り値は画像座標を 0..1 に正規化した [左上, 右上, 右下, 左下]。
/// 検出できなかった／形が不自然な場合は null を返す。
Future<List<Offset>?> detectCardCorners(ui.Image src) async {
  // 解析解像度：四隅の精度を上げるため 480px に拡大（従来 200px）
  const maxDim = 480;
  final scale = maxDim / math.max(src.width, src.height);
  final w = math.max(8, (src.width * scale).round());
  final h = math.max(8, (src.height * scale).round());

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
  final lum = Uint8List(w * h);
  final hist = List<int>.filled(256, 0);
  for (var i = 0; i < w * h; i++) {
    final p = i * 4;
    final v = (0.299 * bytes[p] + 0.587 * bytes[p + 1] + 0.114 * bytes[p + 2])
        .round()
        .clamp(0, 255);
    lum[i] = v;
    hist[v]++;
  }

  final threshold = _otsu(hist, w * h);
  if (threshold <= 0 || threshold >= 255) return null;

  // 輝度しきい値でマスク化 → 収縮して細い反射光を切り離す
  final mask = Uint8List(w * h);
  for (var i = 0; i < w * h; i++) {
    mask[i] = lum[i] >= threshold ? 1 : 0;
  }
  // 収縮半径は画像サイズに比例させる（細い反射を切るのが目的）
  final erodeR = math.max(2, (math.min(w, h) * 0.008).round());
  final eroded = _erode(mask, w, h, erodeR);

  // 画面中央から連結領域をたどる（＝被写体の本体）
  final comp = _floodFill(eroded, w, h, (h ~/ 2) * w + (w ~/ 2));
  if (comp.isEmpty) return null;
  final areaRatio = comp.length / (w * h);
  if (areaRatio < 0.08 || areaRatio > 0.95) return null;

  // 4対角方向の極点を四隅とする
  double minSum = double.infinity, maxSum = -double.infinity;
  double minDiff = double.infinity, maxDiff = -double.infinity;
  var tl = 0, br = 0, tr = 0, bl = 0;
  for (final j in comp) {
    final x = j % w, y = j ~/ w;
    final sd = x + y.toDouble();
    final df = x - y.toDouble();
    if (sd < minSum) {
      minSum = sd;
      tl = j;
    }
    if (sd > maxSum) {
      maxSum = sd;
      br = j;
    }
    if (df > maxDiff) {
      maxDiff = df;
      tr = j;
    }
    if (df < minDiff) {
      minDiff = df;
      bl = j;
    }
  }

  Offset px(int j) => Offset((j % w).toDouble(), (j ~/ w).toDouble());
  final quad = [px(tl), px(tr), px(br), px(bl)];

  // 妥当性チェック：凸四角形で、面積が中央領域と大きく食い違わないこと
  if (!_isConvexQuad(quad)) return null;
  final quadArea = _polygonArea(quad);
  if (quadArea < w * h * 0.05) return null;
  if (quadArea > w * h * 1.6) return null;

  // 収縮ぶんだけ内側に寄っているので、重心から外側へ半収縮分だけ戻す
  var cx = 0.0, cy = 0.0;
  for (final p in quad) {
    cx += p.dx;
    cy += p.dy;
  }
  cx /= 4;
  cy /= 4;
  final grow = 1.0 + (erodeR * 1.6) / math.sqrt(quadArea);
  final refined = [
    for (final p in quad)
      Offset(cx + (p.dx - cx) * grow, cy + (p.dy - cy) * grow),
  ];
  if (!_isConvexQuad(refined)) return null;

  Offset norm(Offset p) => Offset(p.dx / w, p.dy / h);
  return refined.map(norm).toList();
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

List<int> _floodFill(Uint8List mask, int w, int h, int start) {
  final result = <int>[];
  if (start < 0 || start >= mask.length || mask[start] == 0) return result;
  final seen = Uint8List(w * h);
  final queue = <int>[start];
  seen[start] = 1;
  var head = 0;
  while (head < queue.length) {
    final j = queue[head++];
    result.add(j);
    final x = j % w, y = j ~/ w;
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
  return result;
}

bool _isConvexQuad(List<Offset> q) {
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
    final p = q[i], n = q[(i + 1) % q.length];
    a += p.dx * n.dy - n.dx * p.dy;
  }
  return a.abs() / 2;
}

int _otsu(List<int> hist, int total) {
  double sum = 0;
  for (var i = 0; i < 256; i++) {
    sum += i * hist[i];
  }
  double sumB = 0;
  int wB = 0;
  double maxVar = -1;
  int best = 0;
  for (var t = 0; t < 256; t++) {
    wB += hist[t];
    if (wB == 0) continue;
    final wF = total - wB;
    if (wF == 0) break;
    sumB += t * hist[t];
    final mB = sumB / wB;
    final mF = (sum - sumB) / wF;
    final between = wB * wF * (mB - mF) * (mB - mF);
    if (between > maxVar) {
      maxVar = between;
      best = t;
    }
  }
  return best;
}

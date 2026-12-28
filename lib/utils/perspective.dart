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

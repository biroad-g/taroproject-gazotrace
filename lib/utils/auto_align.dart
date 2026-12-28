import 'dart:math' as math;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'card_detect.dart';
import 'feature_match.dart';
import 'perspective.dart';

/// 2枚の写真を「画像の明暗パターン」で直接照合した結果。
class RegistrationResult {
  /// overlay の正規化座標 (0..1) → base の正規化座標 (0..1) への射影変換。
  /// 9要素（3x3 行列の行優先）で、h[8] は 1 に正規化してある。
  final List<double> homography;

  /// 照合を詰めた後の「一致率」（0〜1、1 が完全一致）。
  /// 名前は従来どおり residual だが、中身は正規化相互相関そのもの。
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
  bool get reliable => overlap >= 0.06;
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

/// 変換 hInv（base の正規化座標 → overlay の正規化座標）が
/// 画素でどれだけ拡大しているかを返す。
///
/// 「同じ名刺を拡大して撮った写真」では、overlay に写っている名刺は
/// base より大きい。この値を帯域（線の太さ）に掛けてやらないと、
/// 同じ模様でも太さが食い違って一致率が下がってしまう。
/// 代表値は、中央付近 3x3 点でのヤコビ行列の行列式の中央値の平方根。
double _scaleOf(List<double> hInv, int bw, int bh, int ow, int oh) {
  final dets = <double>[];
  const pts = [0.25, 0.5, 0.75];
  for (final u in pts) {
    for (final v in pts) {
      final ww = hInv[6] * u + hInv[7] * v + hInv[8];
      if (ww.abs() < 1e-9) continue;
      final x = (hInv[0] * u + hInv[1] * v + hInv[2]) / ww;
      final y = (hInv[3] * u + hInv[4] * v + hInv[5]) / ww;
      // ヤコビ行列（正規化座標どうし）
      final j00 = (hInv[0] - x * hInv[6]) / ww;
      final j01 = (hInv[1] - x * hInv[7]) / ww;
      final j10 = (hInv[3] - y * hInv[6]) / ww;
      final j11 = (hInv[4] - y * hInv[7]) / ww;
      // 画素どうしの拡大率に直す
      final det = (j00 * j11 - j01 * j10).abs() * (ow / bw) * (oh / bh);
      if (det.isFinite && det > 1e-6) dets.add(det);
    }
  }
  if (dets.isEmpty) return 1.0;
  dets.sort();
  final med = dets[dets.length ~/ 2];
  return math.sqrt(med).clamp(0.25, 8.0);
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

  final hQuad = invertHomography(_quadHomography(overlayQuad, baseQuad));
  var hInv = hQuad;

  var refined = false;
  var residual = double.infinity;

  // ★ まず「文字や絵の特徴点」で合わせてみる。
  // 紙の四隅は拡大して撮るとはみ出すが、文字の角や線の交差は
  // 拡大しても必ず写っているので、こちらのほうが粘り強い。
  try {
    final fm = await matchByFeatures(base, overlay);
    if (fm != null && fm.inliers >= 8) {
      hInv = invertHomography(fm.homography);
      refined = true;
    }
  } catch (_) {
    // 特徴点が取れない写真もある。その場合は四隅をたよりにする。
  }

  // 照合は「影や照明ムラを消した DoG 画像」で行う。
  // ふつうの明るさのままだと、照明の違いが収束先を狂わせる。
  // ここで 4 通りの向き（0/90/180/270度）を試して最も合うものを選ぶ。
  final coarseB = await _grayFrom(base, 96);
  final coarseO = await _grayFrom(overlay, 96);

  if (coarseB != null && coarseO != null) {
    final dogB = _bandPass(coarseB, 1, 4);
    final dogO = _bandPass(coarseO, 1, 4);
    List<double>? bestH;
    var bestCorr = -2.0;
    for (var shift = 0; shift < 4; shift++) {
      final rotated = [
        for (var i = 0; i < 4; i++) overlayQuad[(i + shift) % 4],
      ];
      var cand = invertHomography(_quadHomography(rotated, baseQuad));
      // DoG どうしの相関が高いほど「同じ模様」なので、それを基準に選ぶ
      var corr = _correlationDog(coarseB, dogB, coarseO, dogO, cand, 1);
      if (shift != 0) corr *= 0.97; // 写真はふつう同じ向き。回転解は少し不利に
      if (corr > bestCorr) {
        bestCorr = corr;
        bestH = cand;
      }
    }
    // 四隅の対応がそのまま正しい場合もあるので、いいほうを採用する
    final corrQuad = _correlationDog(coarseB, dogB, coarseO, dogO, hQuad, 1);
    if (bestH != null && bestCorr > corrQuad) {
      hInv = bestH;
    } else if (corrQuad > 0) {
      hInv = hQuad;
      bestH = hQuad;
    }
    refined = true;
  }

  // 粗い解像度から順に詰めていく（最後に高解像度で追い込む）
  const scales = [128, 256, 480, 768];
  const iters = [24, 20, 14, 10];
  const strides = [1, 1, 2, 2];

  // 紙の内側だけを見るマスク。拡大写真では画面の外側が広く、
  // それを混ぜると一致率が下がるので、名刺の中だけに限定する。
  final bMask = baseQuad.length == 4 ? _shrinkQuad(baseQuad, 0.04) : null;

  for (var s = 0; s < scales.length; s++) {
    final b = await _grayFrom(base, scales[s]);
    final o = await _grayFrom(overlay, scales[s]);
    if (b == null || o == null) continue;

    final res = _refineByNccDog(
      b,
      o,
      hInv,
      iters[s],
      strides[s],
      bQuad: bMask,
      minShare: 0.08,
    );
    if (res != null) {
      hInv = res.$1;
      residual = res.$2;
      refined = true;
    }
  }

  // 四隅がたよりにならない写真（拡大写真・角が画面外）に備えて、
  // 拡大率と向きの総当たりでもう一度探す。良いほうを採用する。
  try {
    final alt = await _searchByScaleAndAngle(base, overlay,
        bQuad: baseQuad.length == 4 ? baseQuad : null);
    if (alt != null) {
      final altH = alt.$1;
      final sc = alt.$2;
      final bb = await _grayFrom(base, 384);
      final oo = await _grayFrom(overlay, 384);
      if (bb != null && oo != null) {
        final ss = math.min(bb.w, bb.h);
        final q1 = math.max(2, (ss * 0.008).round());
        final q2 = math.max(4, (ss * 0.050).round());
        final maskQ = baseQuad.length == 4 ? _shrinkQuad(baseQuad, 0.04) : null;
        final bB = _bandPass(bb, q1, q2);
        final sco = _scaleOf(hInv, bb.w, bb.h, oo.w, oo.h);
        final oB = _bandPass(
          oo,
          math.max(1, (q1 * sco).round()),
          math.max(2, (q2 * sco).round()),
        );
        final cur = _correlate(bb, bB, oo, oB, hInv, maskQ, null, 2).corr;
        if (sc > cur + 0.05) {
          hInv = altH;
          residual = sc;
          refined = true;
        }
      }
    }
  } catch (_) {
    // 予備の探索が失敗しても、これまでの結果は残す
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


/// 拡大率と向きを全方向に総当たりして、大まかな位置合わせの候補を探す。
///
/// 名刺の四隅が画面の外に出てしまう「拡大写真」では、四隅をたよりに
/// 詰める道が使えない。そこで、拡大率と回転角を少しずつ変えながら
/// 一致率を測り、良さそうな上位を出発点にして同じ方法で詰める。
/// 返り値は (base→overlay の変換, その一致率)。見つからなければ null。
Future<(List<double>, double)?> _searchByScaleAndAngle(
  ui.Image base,
  ui.Image overlay, {
  List<Offset>? bQuad,
}) async {
  const maxDim = 96;
  final b = await _grayFrom(base, maxDim);
  final o = await _grayFrom(overlay, maxDim);
  if (b == null || o == null) return null;

  final shortSide = math.min(b.w, b.h);
  final r1 = math.max(2, (shortSide * 0.008).round());
  final r2 = math.max(4, (shortSide * 0.050).round());
  final bBand = _bandPass(b, r1, r2);
  final mask = bQuad == null ? null : _shrinkQuad(bQuad, 0.04);

  // 拡大率の候補（1.18 倍ずつ）
  final scales = <double>[for (var k = 0; k < 22; k++) 0.22 * math.pow(1.18, k)];

  final bands = <double, Float32List>{};
  Float32List bandFor(double s) => bands.putIfAbsent(
        s,
        () => _bandPass(
          o,
          math.max(1, (r1 * s).round()),
          math.max(2, (r2 * s).round()),
        ),
      );

  final cands = <List<dynamic>>[];
  // 位置ずれも粗く探す（拡大写真では名刺が画面のどこに写るか分からない）
  final offs = [for (var k = -4; k <= 4; k++) k * 0.075];
  for (final s in scales) {
    for (var deg = 0; deg < 360; deg += 20) {
      final t = deg * math.pi / 180.0;
      final cs = math.cos(t), sn = math.sin(t);
      // base の正規化座標 → overlay の正規化座標（相似変換）
      final base = <double>[
        s * cs, -s * sn, 0.5 - (s * cs * 0.5 - s * sn * 0.5),
        s * sn, s * cs, 0.5 - (s * sn * 0.5 + s * cs * 0.5),
        0.0, 0.0, 1.0,
      ];
      final sf = _scaleOf(base, b.w, b.h, o.w, o.h);
      final band = bandFor(sf);
      for (final tx in offs) {
        for (final ty in offs) {
          final h = List<double>.from(base);
          h[2] += tx;
          h[5] += ty;
          final res = _correlate(b, bBand, o, band, h, mask, null, 3);
          if (res.overlap < 0.06) continue;
          cands.add([res.corr, h, s]);
        }
      }
    }
  }
  if (cands.isEmpty) return null;
  cands.sort((a, b) => (b[0] as double).compareTo(a[0] as double));

  // 上位の候補を、解像度を上げながら詰める
  (List<double>, double)? best;
  final top = cands.take(6).toList();
  for (final c in top) {
    var h = c[1] as List<double>;
    for (final md in [128, 192, 256, 384, 480]) {
      final bb = await _grayFrom(base, md);
      final oo = await _grayFrom(overlay, md);
      if (bb == null || oo == null) continue;
      final res2 = _refineByNccDog(
        bb,
        oo,
        h,
        md <= 192 ? 26 : 22,
        1,
        bQuad: mask,
        minShare: 0.08,
      );
      if (res2 != null) h = res2.$1;
    }
    // 最終的な一致率（少し間引いて測る）
    final fb = await _grayFrom(base, 384);
    final fo = await _grayFrom(overlay, 384);
    if (fb == null || fo == null) continue;
    final sf = math.min(fb.w, fb.h);
    final fr1 = math.max(2, (sf * 0.008).round());
    final fr2 = math.max(4, (sf * 0.050).round());
    final fbBand = _bandPass(fb, fr1, fr2);
    final sc = _scaleOf(h, fb.w, fb.h, fo.w, fo.h);
    final foBand = _bandPass(
      fo,
      math.max(1, (fr1 * sc).round()),
      math.max(2, (fr2 * sc).round()),
    );
    final fin = _correlate(fb, fbBand, fo, foBand, h, mask, null, 2);
    if (best == null || fin.corr > best.$2) {
      best = (h, fin.corr);
    }
  }
  return best;
}

/// 2枚の写真の一致率を計算する。
///
/// [h] は overlay の正規化座標 (0..1) → base の正規化座標 (0..1) の射影変換。
///
/// ただの明るさの比較ではなく「**照明ムラとコントラスト差を消した線と模様**」
/// （DoG: 差のガウシアン = 帯域通過フィルタ）どうしで比べるので、
/// 撮影条件が違う同じ書類でも高い一致率が出る。
/// [baseQuad] / [overlayQuad] を渡すと、紙の内側だけを比べて
/// 机の汚れや影の影響を除ける（内側が小さすぎる場合は画像全体で比べる）。
Future<MatchScore> computeMatchScore(
  ui.Image base,
  ui.Image overlay,
  List<double> h, {
  List<Offset>? baseQuad,
  List<Offset>? overlayQuad,
}) async {
  const maxDim = 384;
  final b = await _grayFrom(base, maxDim);
  final o = await _grayFrom(overlay, maxDim);
  if (b == null || o == null) {
    return const MatchScore(correlation: 0, overlap: 0);
  }

  // 照明ムラ・コントラスト差・軽いボケを消す（帯域通過）。
  // 帯域の幅は「文字の大きさ」に合わせて決める。狭すぎると
  // 指先ほどのわずかなずれで数値が落ちてしまうので、少し広めに取る。
  final shortSide = math.min(b.w, b.h);
  final r1 = math.max(2, (shortSide * 0.008).round());
  final r2 = math.max(4, (shortSide * 0.050).round());
  final bBand = _bandPass(b, r1, r2);

  final hInv = invertHomography(h);

  // ★ 拡大写真に強くする要点：重ね画像に写っている名刺の大きさは
  // ホモグラフィの拡大率で決まる。拡大写真なら向こうの文字は大きく
  // 写っているので、比べる帯域（線の太さ）も同じだけ太くしてやる。
  // これがないと、同じ名刺でも線の太さが食い違って一致率が落ちる。
  final scale = _scaleOf(hInv, b.w, b.h, o.w, o.h);
  final oBand = _bandPass(
    o,
    math.max(1, (r1 * scale).round()),
    math.max(2, (r2 * scale).round()),
  );
  const stride = 2;

  // 1回目：全体で比べる
  final all = _correlate(b, bBand, o, oBand, hInv, null, null, stride);

  if (baseQuad == null || overlayQuad == null) {
    return MatchScore(correlation: all.corr, overlap: all.overlap);
  }

  // 2回目：紙の内側だけ（余白を少し内側に寄せて縁の影を除く）
  final bIn = _shrinkQuad(baseQuad, 0.04);
  final oIn = _shrinkQuad(overlayQuad, 0.04);
  final card = _correlate(b, bBand, o, oBand, hInv, bIn, oIn, 1);

  // 紙が画面のごく一部しかない場合は、全体の数値を採用する
  if (card.overlap < 0.03 || card.count < 2000) {
    return MatchScore(
      correlation: math.max(all.corr, card.corr),
      overlap: all.overlap,
    );
  }

  // 紙の内側のほうが明らかに当てになるので、こちらを採用
  return MatchScore(
    correlation: card.corr,
    overlap: math.max(all.overlap, card.overlap),
  );
}

class _Corr {
  final double corr;
  final double overlap;
  final int count;
  const _Corr(this.corr, this.overlap, this.count);
}

/// 四角形を中心を保って少し縮める（影や余白を避けるため）
List<Offset> _shrinkQuad(List<Offset> q, double t) {
  var cx = 0.0, cy = 0.0;
  for (final p in q) {
    cx += p.dx;
    cy += p.dy;
  }
  cx /= q.length;
  cy /= q.length;
  return [
    for (final p in q)
      Offset(p.dx + (cx - p.dx) * t, p.dy + (cy - p.dy) * t),
  ];
}

/// 凸四角形の内側かどうか
bool _insideQuad(List<Offset> q, double u, double v) {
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

_Corr _correlate(
  _Gray b,
  Float32List bBand,
  _Gray o,
  Float32List oBand,
  List<double> hInv,
  List<Offset>? bQuad,
  List<Offset>? oQuad,
  int stride,
) {
  var sumB = 0.0, sumO = 0.0, sumBB = 0.0, sumOO = 0.0, sumBO = 0.0;
  var count = 0;
  var total = 0;

  for (var j = 0; j < b.h; j += stride) {
    final v = (j + 0.5) / b.h;
    for (var i = 0; i < b.w; i += stride) {
      total++;
      final u = (i + 0.5) / b.w;
      if (bQuad != null && !_insideQuad(bQuad, u, v)) continue;

      // base の点 → overlay の点へ（base→overlay の変換は h の逆行列）
      final ww = hInv[6] * u + hInv[7] * v + 1.0;
      if (ww.abs() < 1e-9) continue;
      final x = (hInv[0] * u + hInv[1] * v + hInv[2]) / ww;
      final y = (hInv[3] * u + hInv[4] * v + hInv[5]) / ww;
      if (x < 0 || x > 1 || y < 0 || y > 1) continue;
      if (oQuad != null && !_insideQuad(oQuad, x, y)) continue;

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
      final ov = oBand[i00] * (1 - fx) * (1 - fy) +
          oBand[i10] * fx * (1 - fy) +
          oBand[i01] * (1 - fx) * fy +
          oBand[i11] * fx * fy;
      final bv = bBand[j * b.w + i];
      sumB += bv;
      sumO += ov;
      sumBB += bv * bv;
      sumOO += ov * ov;
      sumBO += bv * ov;
      count++;
    }
  }

  if (count < 64) return const _Corr(0, 0, 0);

  final n = count.toDouble();
  final meanB = sumB / n;
  final meanO = sumO / n;
  final varB = sumBB / n - meanB * meanB;
  final varO = sumOO / n - meanO * meanO;
  final cov = sumBO / n - meanB * meanO;
  final denom = math.sqrt(math.max(varB, 0) * math.max(varO, 0));
  return _Corr(
    denom > 1e-9 ? cov / denom : 0.0,
    count / math.max(total, 1),
    count,
  );
}

// ---------------------------------------------------------------- 内部実装

/// 平均値 0・標準偏差 1 に揃えて、明るさの好みを消す
void _zeroMeanUnitVar(Float32List d) {
  final n = d.length;
  var s = 0.0;
  var s2 = 0.0;
  for (var i = 0; i < n; i++) {
    s += d[i];
    s2 += d[i] * d[i];
  }
  final mean = s / n;
  final std = math.sqrt(math.max(s2 / n - mean * mean, 1e-6));
  for (var i = 0; i < n; i++) {
    d[i] = (d[i] - mean) / std;
  }
}

/// ボックス平均（積分しない素直な実装：半径ぶんの単純平均）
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

/// 差のガウシアン（DoG）= 照明ムラを消して線と模様だけを取り出す
Float32List _bandPass(_Gray g, int r1, int r2) {
  final a = _boxBlur(g.data, g.w, g.h, r1);
  final b = _boxBlur(g.data, g.w, g.h, r2);
  final out = Float32List(a.length);
  for (var i = 0; i < a.length; i++) {
    out[i] = a[i] - b[i];
  }
  _zeroMeanUnitVar(out);
  return out;
}

// ---------------------------------------------------------------- DoG で ECC

/// DoG 画像どうしの正規化相互相関（向き・大まかな位置の候補を選ぶため）
double _correlationDog(
  _Gray b,
  Float32List bDog,
  _Gray o,
  Float32List oDog,
  List<double> h,
  int stride,
) {
  var sumB = 0.0, sumO = 0.0, sumBB = 0.0, sumOO = 0.0, sumBO = 0.0;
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
      final ov = oDog[i00] * (1 - fx) * (1 - fy) +
          oDog[i10] * fx * (1 - fy) +
          oDog[i01] * (1 - fx) * fy +
          oDog[i11] * fx * fy;
      final bv = bDog[j * b.w + i];
      sumB += bv;
      sumO += ov;
      sumBB += bv * bv;
      sumOO += ov * ov;
      sumBO += bv * ov;
      count++;
    }
  }
  if (count < 200) return -1;
  final n = count.toDouble();
  final meanB = sumB / n;
  final meanO = sumO / n;
  final varB = sumBB / n - meanB * meanB;
  final varO = sumOO / n - meanO * meanO;
  final cov = sumBO / n - meanB * meanO;
  final denom = math.sqrt(math.max(varB, 0) * math.max(varO, 0));
  return denom > 1e-9 ? cov / denom : 0.0;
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


// ------------------------------------------------- NCC を最大化する精密化

/// 「一致率（正規化相互相関）」そのものを最大化するように射影変換を詰める。
///
/// 以前は二乗誤差（明るさの差）を最小化していたが、それだと
/// 「明るさのレベルを合わせる」方向に引っぱられて、いちばん大事な
/// 一致率が下がることがあった。ここでは評価関数を一致率そのものにして、
/// 必ず「一致率が上がるときだけ」変換を採用する。
///
/// 返り値は (補正した変換, そのときの一致率)。
(List<double>, double)? _refineByNccDog(
  _Gray b,
  _Gray o,
  List<double> hInit,
  int maxIter,
  int stride, {
  List<Offset>? bQuad,
  double minShare = 0.0,
}) {
  final shortSide = math.min(b.w, b.h);
  final r1 = math.max(2, (shortSide * 0.008).round());
  final r2 = math.max(4, (shortSide * 0.050).round());
  final bBand = _bandPass(b, r1, r2);

  // 拡大率に応じて重ね画像の帯域を太くする。
  // 拡大写真では向こうの文字が大きく写っているので、
  // 同じ太さのフィルタで見ると線が食い違ってしまう。
  final bandCache = <int, Float32List>{};
  Float32List bandFor(double scale) {
    final s = scale.clamp(0.25, 8.0);
    final key = (s * 50).round();
    return bandCache.putIfAbsent(
      key,
      () => _bandPass(
        o,
        math.max(1, (r1 * s).round()),
        math.max(2, (r2 * s).round()),
      ),
    );
  }

  var h = List<double>.from(hInit);
  var scale = _scaleOf(h, b.w, b.h, o.w, o.h);
  var best = _correlate(b, bBand, o, bandFor(scale), h, bQuad, null, stride).corr;
  if (!best.isFinite) return null;

  final cap = ((b.w ~/ stride) + 1) * ((b.h ~/ stride) + 1);
  final bv = Float64List(cap);
  final ovv = Float64List(cap);
  final jac = Float64List(cap * 8);
  final a = Float64List(64);
  final g = Float64List(8);

  for (var iter = 0; iter < maxIter; iter++) {
    scale = _scaleOf(h, b.w, b.h, o.w, o.h);
    final oBand = bandFor(scale);
    var n = 0;
    for (var j = 0; j < b.h; j += stride) {
      final v = (j + 0.5) / b.h;
      for (var i = 0; i < b.w; i += stride) {
        final u = (i + 0.5) / b.w;
        if (bQuad != null && !_insideQuad(bQuad, u, v)) continue;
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

        bv[n] = bBand[j * b.w + i];
        ovv[n] = oBand[i00] * w00 +
            oBand[i10] * w10 +
            oBand[i01] * w01 +
            oBand[i11] * w11;

        // overlay 画像の勾配（正規化座標あたり）
        final sx = ((oBand[i10] - oBand[i00]) * (1 - fy) +
                (oBand[i11] - oBand[i01]) * fy) *
            o.w;
        final sy = ((oBand[i01] - oBand[i00]) * (1 - fx) +
                (oBand[i11] - oBand[i10]) * fx) *
            o.h;

        final inv = 1.0 / ww;
        final s = sx * x + sy * y;
        final k = n * 8;
        jac[k] = sx * u * inv;
        jac[k + 1] = sx * v * inv;
        jac[k + 2] = sx * inv;
        jac[k + 3] = sy * u * inv;
        jac[k + 4] = sy * v * inv;
        jac[k + 5] = sy * inv;
        jac[k + 6] = -u * s * inv;
        jac[k + 7] = -v * s * inv;
        n++;
      }
    }
    if (n < 200) break;

    // 平均を引いて「明るさの好み」を消す
    var mb = 0.0, mo = 0.0;
    for (var k = 0; k < n; k++) {
      mb += bv[k];
      mo += ovv[k];
    }
    mb /= n;
    mo /= n;
    var nb = 0.0, no = 0.0;
    for (var k = 0; k < n; k++) {
      final db = bv[k] - mb;
      final dO = ovv[k] - mo;
      nb += db * db;
      no += dO * dO;
    }
    nb = math.sqrt(nb);
    no = math.sqrt(no);
    if (nb < 1e-9 || no < 1e-9) break;

    // 正規化した2つの模様の差を最小化 = 一致率の最大化
    a.fillRange(0, 64, 0);
    g.fillRange(0, 8, 0);
    for (var k = 0; k < n; k++) {
      final res = (ovv[k] - mo) / no - (bv[k] - mb) / nb;
      final base = k * 8;
      for (var p = 0; p < 8; p++) {
        final jp = jac[base + p] / no;
        g[p] += jp * res;
        for (var q = p; q < 8; q++) {
          a[p * 8 + q] += jp * (jac[base + q] / no);
        }
      }
    }
    for (var p = 0; p < 8; p++) {
      for (var q = p + 1; q < 8; q++) {
        a[q * 8 + p] = a[p * 8 + q];
      }
    }

    var trace = 0.0;
    for (var p = 0; p < 8; p++) {
      trace += a[p * 8 + p];
    }
    final damp = math.max(trace * 1e-6, 1e-12);
    final m = List<List<double>>.generate(8, (_) => List<double>.filled(9, 0));
    for (var p = 0; p < 8; p++) {
      for (var q = 0; q < 8; q++) {
        m[p][q] = a[p * 8 + q];
      }
      m[p][p] += damp;
      m[p][8] = -g[p];
    }
    final delta = solveLinearSystem(m, 8);

    // 一致率が上がったときだけ採用（下がるならステップを縮める）
    var step = 1.0;
    var accepted = false;
    for (var k = 0; k < 6; k++) {
      final cand = [
        for (var p = 0; p < 8; p++) h[p] + delta[p] * step,
        h[8],
      ];
      final hn = _normalizeHomography(cand);
      final ev = _correlate(b, bBand, o, bandFor(scale), hn, bQuad, null, stride);
      final sc = ev.corr;
      if (sc > best + 1e-9 && ev.overlap >= minShare) {
        h = hn;
        best = sc;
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

  return (h, best);
}
